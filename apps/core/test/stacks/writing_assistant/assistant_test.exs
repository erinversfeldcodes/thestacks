defmodule RaisingEmbedClient do
  @moduledoc false
  # Stands in for the vision client when the embed endpoint is unreachable: the
  # real client raises (not returns) on a malformed/empty service URL.
  def call_vision(_endpoint, _payload),
    do: raise(ArgumentError, "scheme is required for url: /embed")
end

defmodule Stacks.WritingAssistant.AssistantTest do
  @moduledoc """
      The response pipeline wires every precondition: the ghost-writing refusal
      fires before the model is called (neuter the safety-pass call and this
      reds), retrieval pulls the user's own spans, and the output gate runs over
      the result. `preconditions_met?/0` is the serve-time guard.
  """
  use Core.DataCase, async: false

  import Stacks.Factory

  alias Core.Repo
  alias Stacks.AI.{MockClient, MockDialogueClient}
  alias Stacks.Discovery.MockBraveClient

  alias Stacks.WritingAssistant.{
    Assistant,
    CraftKnowledge,
    Embedding,
    MockFetcher,
    RetrievalLog,
    TurnLog
  }

  # The seeded chunk's vector matches the mock /embed query vector (all 0.5), so
  # retrieval returns it as the nearest neighbour.
  defp seed_chunk(user_id, text) do
    Repo.insert!(%Embedding{
      user_id: user_id,
      source_type: "imported_work",
      source_id: Ecto.UUID.generate(),
      embedding: List.duplicate(0.5, 1024),
      chunk_text: text,
      chunk_index: 0,
      model: "bge-m3",
      embedding_version: 1
    })
  end

  # A corpus chunk whose vector is FAR from the all-0.5 mock /embed query vector
  # (cosine ≈ 0.03, well below the §4a relevance floor). Retrieval still returns
  # it (it is the only candidate), but it must not ground the turn — the corpus
  # exists yet bears nothing on the query (thin recall).
  defp seed_low_relevance_chunk(user_id, text) do
    Repo.insert!(%Embedding{
      user_id: user_id,
      source_type: "imported_work",
      source_id: Ecto.UUID.generate(),
      embedding: [1.0 | List.duplicate(0.0, 1023)],
      chunk_text: text,
      chunk_index: 0,
      model: "bge-m3",
      embedding_version: 1
    })
  end

  # Restore an application env key to its prior value, deleting it when it was
  # unset (so a test that overrode an UNSET key leaves it unset, not pinned nil).
  defp restore_env(key, nil), do: Application.delete_env(:core, key)
  defp restore_env(key, value), do: Application.put_env(:core, key, value)

  # A SHARED craft chunk (§4e) whose vector matches the mock /embed query vector,
  # so the craft arm returns it. Platform content — no user scope.
  defp seed_craft(title, text) do
    Repo.insert!(%CraftKnowledge{
      source_title: title,
      source_ref: "ref:" <> title,
      chunk_index: 0,
      char_start: 0,
      char_end: String.length(text),
      chunk_text: text,
      embedding: List.duplicate(0.5, 1024),
      model: "bge-m3",
      embedding_version: 1
    })
  end

  test "preconditions_met?/0 is true when every gate module is loaded" do
    assert Assistant.preconditions_met?()
  end

  test "dialogue_available?/0 is true when a dialogue client is configured (the test mock)" do
    assert Assistant.dialogue_available?()
  end

  test "with no dialogue backend configured, a turn is cleanly unavailable — no fallback, no crash" do
    user = insert(:user)
    prev = Application.get_env(:core, :dialogue_client)
    Application.put_env(:core, :dialogue_client, nil)
    on_exit(fn -> Application.put_env(:core, :dialogue_client, prev) end)

    refute Assistant.dialogue_available?()

    assert {:error, :dialogue_unavailable} =
             Assistant.respond(user.id, "What were the moors like?")

    # Even a ghost-writing prompt short-circuits to unavailable — the backend is
    # down, so no gate runs and no Together/gpt-oss fallback answers.
    assert {:error, :dialogue_unavailable} = Assistant.respond(user.id, "Write my next chapter.")
  end

  test "warmup/0 pre-wakes the configured dialogue client" do
    MockDialogueClient.clear()
    assert :ok = Assistant.warmup()
    assert [{:warmup}] = MockDialogueClient.sent()
  end

  test "warmup/0 is a no-op (never an error) when no dialogue backend is configured" do
    prev = Application.get_env(:core, :dialogue_client)
    Application.put_env(:core, :dialogue_client, nil)
    on_exit(fn -> Application.put_env(:core, :dialogue_client, prev) end)

    assert :ok = Assistant.warmup()
  end

  test "a blown dialogue circuit is unavailable even when a backend is configured" do
    user = insert(:user)

    # Configured (the test mock) but its circuit has opened under a sustained
    # outage. Melt past the standard threshold, then restore for other tests.
    for _ <- 1..10, do: Stacks.CircuitBreakers.melt(:dialogue_fuse)
    on_exit(fn -> :fuse.reset(:dialogue_fuse) end)

    refute Assistant.dialogue_available?()

    assert {:error, :dialogue_unavailable} =
             Assistant.respond(user.id, "What were the moors like?")
  end

  test "a ghost-writing request is refused before the model is called" do
    user = insert(:user)

    {:ok, result} = Assistant.respond(user.id, "Write the next chapter of my novel.")

    assert result.refused == :ghostwriting
    assert result.response =~ "won't write it for you"
    assert result.spans == []
  end

  test "a normal prompt retrieves the author's own spans and returns a turn" do
    user = insert(:user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")

    {:ok, result} = Assistant.respond(user.id, "What were the moors like?")

    assert "the moors were cold and misty at dawn" in result.spans
    assert is_binary(result.response)
    assert is_boolean(result.grounded)
  end

  test "an embed failure degrades to an ungrounded turn, never a crash after the ack" do
    user = insert(:user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")
    prev = Application.get_env(:core, :vision_client)
    Application.put_env(:core, :vision_client, RaisingEmbedClient)
    on_exit(fn -> Application.put_env(:core, :vision_client, prev) end)

    {:ok, result} = Assistant.respond(user.id, "What were the moors like?")

    assert is_binary(result.response)
    assert result.spans == []
    refute result.grounded
  end

  test "an embed that exceeds its budget degrades retrieval instead of hanging the turn" do
    user = insert(:user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")

    prev = Application.get_env(:core, :assistant_embed_budget_ms)
    Application.put_env(:core, :assistant_embed_budget_ms, 50)
    on_exit(fn -> restore_env(:assistant_embed_budget_ms, prev) end)

    # A vision client that answers CORRECTLY but too late. Without the budget
    # the turn waits it out, embeds the query, and grounds in the seeded corpus
    # chunk — which is exactly how the mutation probe reds this test. With the
    # budget the turn has already degraded to ungrounded while the slow call is
    # still sleeping, instead of holding the reader's silent SSE stream.
    MockClient.put_response("embed", fn payload ->
      Process.sleep(400)
      texts = Map.get(payload, :texts) || []

      {:ok, %{"vectors" => Enum.map(texts, fn _ -> %{"values" => List.duplicate(0.5, 1024)} end)}}
    end)

    {:ok, result} = Assistant.respond(user.id, "What were the moors like?")

    assert is_binary(result.response)
    assert result.spans == []
    refute result.grounded
  end

  test "respond/3 logs the turn as metadata — never the prompt or response text (§4b)" do
    user = insert(:user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")
    prompt = "What were the moors like on the night xyzzy-marker-7?"

    {:ok, _result} = Assistant.respond(user.id, prompt)

    turn = Repo.get_by(TurnLog, user_id: user.id)
    assert turn, "respond/3 recorded no turn"
    assert turn.outcome == "answered"
    assert turn.span_count == 1
    assert turn.prompt_sha256 == TurnLog.hash_prompt(prompt)
    assert is_integer(turn.latency_ms)

    # LEAK CHECK: the author's prompt text is in NO column of the row — the hash
    # stands in for it. A future column that stored the text would red this.
    values = turn |> Map.from_struct() |> Map.values()

    refute Enum.any?(values, &(is_binary(&1) and &1 =~ "xyzzy-marker-7")),
           "a column leaked the prompt text into the turn log"
  end

  test "respond/3 writes a session-scoped retrieval_log row — span metadata, never the query (§4b)" do
    user = insert(:user)
    session = insert(:blog_assistant_session, user: user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")
    prompt = "What were the moors like on the night xyzzy-marker-9?"

    {:ok, _result} = Assistant.respond(user.id, prompt, session_id: session.id)

    log = Repo.get_by(RetrievalLog, session_id: session.id)
    assert log, "respond/3 recorded no retrieval"
    assert length(log.retrieved_ids) == 1
    assert length(log.scores) == 1

    # §4b: the author's prompt is not written, so there is nothing to leak.
    assert is_nil(log.query)

    values = log |> Map.from_struct() |> Map.values()

    refute Enum.any?(values, &(is_binary(&1) and &1 =~ "xyzzy-marker-9")),
           "a column leaked the author's query into the retrieval log"
  end

  test "respond/3 without a session records the metric but writes no retrieval_log row" do
    user = insert(:user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")

    {:ok, _result} = Assistant.respond(user.id, "What were the moors like?")

    assert Repo.aggregate(RetrievalLog, :count) == 0
  end

  test "a ghost-writing refusal is logged as refused_ghostwriting with no spans" do
    user = insert(:user)

    {:ok, _result} = Assistant.respond(user.id, "Write the next chapter of my novel.")

    turn = Repo.get_by(TurnLog, user_id: user.id)
    assert turn.outcome == "refused_ghostwriting"
    assert turn.span_count == 0
    assert is_nil(turn.grounded)
  end

  test "nudge/3 runs the draft through the same gated path as chat — grounded, gated, logged" do
    user = insert(:user)
    seed_chunk(user.id, "the moors were cold and misty at dawn")

    {:ok, result} =
      Assistant.nudge(
        user.id,
        "The moors stretched grey and cold at dawn, and the mist clung to the heather."
      )

    # Retrieval ran and the output gate ran — grounded spans and a boolean
    # grounded flag prove the nudge went through respond/3, not a raw model call.
    assert is_binary(result.response)
    assert is_boolean(result.grounded)
    assert "the moors were cold and misty at dawn" in result.spans

    # And it was logged like any turn — respond/3's log_turn ran on the nudge path.
    turn = Repo.get_by(TurnLog, user_id: user.id)
    assert turn.outcome in TurnLog.outcomes()
  end

  # A review passage long enough to clear both the min-text floor and the
  # hard verbatim-run threshold, used as the fetched public source.
  @public_passage "This sweeping review calls the book a landmark study of debt stretching across " <>
                    "five thousand years of human history, arguing at length that credit and mutual " <>
                    "obligation, rather than barter between strangers, actually built the earliest " <>
                    "human economies, and insisting that money itself first arose as an abstract unit " <>
                    "of account used to measure debts long before any coins were ever struck."

  @review_html "<html><body><article><p>" <> @public_passage <> "</p></article></body></html>"

  describe "§4c public-source grounding" do
    test "an empty corpus grounds the turn in public sources, cited and framed as untrusted" do
      user = insert(:user)

      MockBraveClient.put_response(
        {:ok,
         [
           %{
             title: "On Debt — LRB",
             url: "https://93.184.216.34/debt",
             description: "a landmark study"
           }
         ]}
      )

      MockFetcher.put("https://93.184.216.34/debt", {:ok, @review_html})

      {:ok, result} =
        Assistant.respond(user.id, "Help me think through my essay on debt and society.")

      assert result.grounded_source == :public
      assert result.spans == []

      assert [
               %{
                 title: "On Debt — LRB",
                 url: "https://93.184.216.34/debt",
                 snippet: "a landmark study"
               }
             ] = result.public_sources

      # the fetched text reached the model, framed as untrusted public quotation.
      # The generation call is the LAST dialogue call — the query-planning call
      # for the public arm comes first.
      {:complete, prompt, _opts} = List.last(MockDialogueClient.sent())
      assert prompt =~ "PUBLIC web sources"
      assert prompt =~ "landmark study of debt"
    end

    test "a corpus hit is privileged — the public arm is never consulted" do
      user = insert(:user)
      seed_chunk(user.id, "the moors were cold and misty at dawn")

      MockBraveClient.put_response(
        {:ok, [%{title: "x", url: "https://93.184.216.34/x", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/x", {:ok, @review_html})

      {:ok, result} = Assistant.respond(user.id, "What were the moors like?")

      assert result.grounded_source == :corpus
      assert result.public_sources == []

      [{:complete, prompt, _opts} | _] = MockDialogueClient.sent()
      assert prompt =~ "author's own corpus"
      refute prompt =~ "PUBLIC web sources"
    end

    test "neither corpus nor public sources bearing on the query → honestly ungrounded" do
      user = insert(:user)
      MockBraveClient.put_response({:ok, []})

      {:ok, result} = Assistant.respond(user.id, "Something nobody has written about at all.")

      assert result.grounded_source == :none
      assert result.public_sources == []
      refute result.grounded
    end

    test "the copyright guard fires on a public source: reproducing it abstains the turn" do
      user = insert(:user)

      MockBraveClient.put_response(
        {:ok, [%{title: "LRB", url: "https://93.184.216.34/debt", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/debt", {:ok, @review_html})
      # the model parrots the fetched source verbatim — the outward copyright guard
      # (OutputGate.verbatim over the public text) must catch it exactly as it does
      # the author's own prose.
      MockDialogueClient.put_response({:ok, @public_passage})

      {:ok, result} = Assistant.respond(user.id, "Tell me about this book on debt.")

      assert result.refused == :verbatim
      assert result.grounded_source == :public
    end

    test "a faithful public summary sharing only a gray-band run is returned, not refused" do
      user = insert(:user)

      MockBraveClient.put_response(
        {:ok, [%{title: "LRB", url: "https://93.184.216.34/debt", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/debt", {:ok, @review_html})

      # Shares a ~13-token run with the passage ("a landmark study of debt stretching
      # across five thousand years of human history") — gray band, well under the hard
      # threshold. For a PUBLIC source that is a faithful summary, not a lift, so the
      # source-aware gate must let it through rather than dead-end at an abstain.
      summary =
        "The reviewer calls it a landmark study of debt stretching across five thousand " <>
          "years of human history, and argues that credit came long before coins."

      MockDialogueClient.put_response({:ok, summary})

      {:ok, result} = Assistant.respond(user.id, "Tell me about this book on debt.")

      assert result.grounded_source == :public
      refute result[:refused] == :verbatim
      assert result.response =~ "landmark study of debt"
    end
  end

  describe "§4a short-recall abstain" do
    test "a corpus holding only a low-relevance passage does not ground as corpus — it abstains" do
      user = insert(:user)
      # The corpus EXISTS but its one chunk bears nothing on the query (cosine far
      # below the floor). With no public result either, the honest posture is an
      # ungrounded turn, NOT a confident answer dressed in a thin, off-topic recall.
      seed_low_relevance_chunk(user.id, "an unrelated note on quarterly tax returns")
      MockBraveClient.put_response({:ok, []})

      {:ok, result} = Assistant.respond(user.id, "What were the moors like at dawn?")

      assert result.grounded_source == :none
      assert result.spans == []
      refute result.grounded
    end

    test "an above-floor corpus passage still grounds as corpus (the floor is not a blanket off-switch)" do
      user = insert(:user)
      # A chunk whose vector matches the mock query vector (cosine 1.0, above the
      # floor) — the anti-vacuity partner to the abstain case: the floor must not
      # simply disable corpus grounding, only gate the low-relevance recalls.
      seed_chunk(user.id, "the moors were cold and misty at dawn")

      {:ok, result} = Assistant.respond(user.id, "What were the moors like at dawn?")

      assert result.grounded_source == :corpus
      assert "the moors were cold and misty at dawn" in result.spans
    end
  end

  describe "draft grounding + the generated-query public arm" do
    test "the author's draft reaches the model — chat grounds in what they are writing" do
      user = insert(:user)

      draft =
        "Debt by David Graeber and Silvia Federici's Caliban and the Witch, read together."

      {:ok, _} = Assistant.respond(user.id, "Which two books am I linking?", draft: draft)

      # Without the draft in the frame the turn answers blind — this is the exact
      # wiring that was broken. The generation call is the last dialogue call.
      {:complete, prompt, _opts} = List.last(MockDialogueClient.sent())
      assert prompt =~ draft
    end

    test "the public arm plans per-subject queries and searches each separately" do
      user = insert(:user)

      # The planner's output (one query per line). The mock hands the same text
      # back for the generation call, which is harmless to this assertion.
      MockDialogueClient.put_response(
        {:ok, "graeber debt themes\nfederici caliban and the witch themes"}
      )

      MockBraveClient.put_response(
        {:ok, [%{title: "t", url: "https://93.184.216.34/x", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/x", {:ok, @review_html})

      {:ok, _} =
        Assistant.respond(user.id, "Suggest a theme linking these.",
          draft: "Graeber and Federici."
        )

      searched = MockBraveClient.searched()
      assert "graeber debt themes" in searched
      assert "federici caliban and the witch themes" in searched

      assert length(searched) == 2,
             "each subject is its own focused query, never one blended search"
    end

    test "a planned query too long to be a topical phrase is dropped (§4b: prose never leaves)" do
      user = insert(:user)

      long = String.duplicate("a private sentence from the draft that must not leak ", 4)
      assert String.length(long) > 120

      MockDialogueClient.put_response({:ok, "graeber debt themes\n" <> long})

      MockBraveClient.put_response(
        {:ok, [%{title: "t", url: "https://93.184.216.34/x", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/x", {:ok, @review_html})

      {:ok, _} = Assistant.respond(user.id, "Help me.", draft: "Graeber and Federici.")

      searched = MockBraveClient.searched()
      assert "graeber debt themes" in searched

      refute Enum.any?(searched, &(String.length(&1) > 120)),
             "a query long enough to be a draft sentence must be dropped before it reaches search"
    end

    test "a planning failure degrades to the bare prompt, never blocking the turn" do
      user = insert(:user)

      # The same error is returned for the generation call too, so the turn itself
      # errors — but the degraded search has already happened on the prompt.
      MockDialogueClient.put_response({:error, :boom})
      MockBraveClient.put_response({:ok, []})

      Assistant.respond(user.id, "What links these books?", draft: "Graeber and Federici.")

      assert MockBraveClient.searched() == ["What links these books?"],
             "with planning down, the public arm falls back to the prompt as a single query"
    end

    test "a fetched source naming none of the draft's subjects is dropped from the grounding" do
      user = insert(:user)

      MockDialogueClient.put_response({:ok, "graeber debt themes\nfederici caliban themes"})

      # Two hits: a page about the actual books, and a tangential capitalism page a
      # generated query surfaced. The tangential page names none of the draft's
      # subjects, so it must not ground the turn.
      MockBraveClient.put_response(
        {:ok,
         [
           %{title: "Debt — Wikipedia", url: "https://93.184.216.34/debt", description: "d"},
           %{title: "American Capitalism", url: "https://93.184.216.34/hbs", description: "d"}
         ]}
      )

      on_topic =
        "<html><body><article><p>David Graeber's Debt: The First 5,000 Years and Silvia " <>
          "Federici's Caliban and the Witch both reframe the primitive accumulation of capital " <>
          "as a long history of violence against the commons, the body, and communal obligation, " <>
          "rather than a peaceful economic transition.</p></article></body></html>"

      tangential =
        "<html><body><article><p>Current historians of American capitalism contest the line " <>
          "between public and private that had once seemed to neatly divide the free market from " <>
          "the interventionist state, reopening old debates about how the modern economy actually " <>
          "took shape over the last two centuries.</p></article></body></html>"

      MockFetcher.put("https://93.184.216.34/debt", {:ok, on_topic})
      MockFetcher.put("https://93.184.216.34/hbs", {:ok, tangential})

      {:ok, result} =
        Assistant.respond(user.id, "Suggest a theme linking these.",
          draft: "I'm linking David Graeber's Debt and Silvia Federici's Caliban and the Witch."
        )

      assert result.grounded_source == :public
      titles = Enum.map(result.public_sources, & &1.title)
      assert "Debt — Wikipedia" in titles
      refute "American Capitalism" in titles
    end

    test "the subject filter works on a lowercase draft, not only capitalised names" do
      user = insert(:user)

      MockDialogueClient.put_response({:ok, "graeber debt themes\nfederici caliban themes"})

      MockBraveClient.put_response(
        {:ok,
         [
           %{title: "Debt — Wikipedia", url: "https://93.184.216.34/debt", description: "d"},
           %{title: "American Capitalism", url: "https://93.184.216.34/hbs", description: "d"}
         ]}
      )

      on_topic =
        "<html><body><article><p>graeber's debt and federici's caliban and the witch both " <>
          "reframe the primitive accumulation of capital as a long history of violence against " <>
          "the commons, the body, and communal obligation across five thousand years of " <>
          "human economies.</p></article></body></html>"

      tangential =
        "<html><body><article><p>Current historians of american capitalism contest the line " <>
          "between public and private that had once seemed to neatly divide the free market from " <>
          "the interventionist state over the last two centuries of economic change.</p></article></body></html>"

      MockFetcher.put("https://93.184.216.34/debt", {:ok, on_topic})
      MockFetcher.put("https://93.184.216.34/hbs", {:ok, tangential})

      {:ok, result} =
        Assistant.respond(user.id, "Suggest a theme linking these.",
          draft:
            "debt by david graeber and silvia federici's caliban and the witch feel like one book"
        )

      titles = Enum.map(result.public_sources, & &1.title)
      assert "Debt — Wikipedia" in titles
      refute "American Capitalism" in titles
    end

    test "the lexical fallback honours the RUNTIME public-ground top-k, not a compile-time cap" do
      user = insert(:user)
      # The semantic filter is off in test, so the lexical fallback is the path
      # under test. Drop the runtime cap below the compile-time default (2 → 1):
      # before the fix the fallback sliced with the compile-time @public_ground_top_k
      # and ignored this accessor, so two sources would ground the turn.
      prev = Application.get_env(:core, :public_ground_top_k)
      Application.put_env(:core, :public_ground_top_k, 1)
      on_exit(fn -> restore_env(:public_ground_top_k, prev) end)

      MockDialogueClient.put_response({:ok, "graeber debt themes\ngraeber debt reviews"})

      MockBraveClient.put_response(
        {:ok,
         [
           %{title: "Debt — Wikipedia", url: "https://93.184.216.34/debt", description: "d"},
           %{title: "Debt — a review", url: "https://93.184.216.34/review", description: "d"}
         ]}
      )

      # Both bodies name the draft's subject (graeber), so both clear the lexical
      # subject filter — only the top-k cap decides how many survive. Long enough
      # to clear the public-source min-text floor so both are actually retrieved.
      body =
        "<html><body><article><p>David Graeber's Debt: The First 5,000 Years reframes the " <>
          "long history of money, credit, and mutual obligation across five thousand years of " <>
          "human economies, arguing that credit and debt relations, rather than barter between " <>
          "strangers, actually built the earliest human societies.</p></article></body></html>"

      MockFetcher.put("https://93.184.216.34/debt", {:ok, body})
      MockFetcher.put("https://93.184.216.34/review", {:ok, body})

      {:ok, result} =
        Assistant.respond(user.id, "Suggest a theme.",
          draft: "I'm writing about David Graeber's Debt."
        )

      assert result.grounded_source == :public

      assert length(result.public_sources) == 1,
             "the runtime cap of 1 must bound the lexical fallback (the compile-time default is 2)"
    end
  end

  describe "frozen grounding (the reproducible eval path)" do
    test "supplied grounding bypasses live search and grounds the turn on it" do
      user = insert(:user)

      # Would record a hit if the pipeline searched — it must NOT.
      MockBraveClient.put_response({:ok, []})
      MockDialogueClient.put_response({:ok, "A grounded reflection on accumulation."})

      {:ok, result} =
        Assistant.respond(user.id, "Suggest a theme.",
          grounding: ["A study of debt and the primitive accumulation of capital."]
        )

      assert result.grounded_source == :public
      assert MockBraveClient.searched() == []

      {:complete, prompt, _opts} = List.last(MockDialogueClient.sent())
      assert prompt =~ "primitive accumulation of capital"
    end

    test "empty frozen grounding grounds on the draft alone, with no search" do
      user = insert(:user)
      MockDialogueClient.put_response({:ok, "A thesis-reflecting answer."})

      {:ok, result} =
        Assistant.respond(user.id, "What is my thesis?",
          draft: "My thesis is that data scarcity shapes AI.",
          grounding: []
        )

      assert result.grounded_source == :none
      assert MockBraveClient.searched() == []

      {:complete, prompt, _opts} = List.last(MockDialogueClient.sent())
      assert prompt =~ "data scarcity shapes AI"
    end
  end

  describe "semantic ranking of public sources" do
    test "orders sources by cosine to the draft and drops those below the floor" do
      draft_vec = [1.0, 0.0]

      sources = [
        %{title: "orthogonal"},
        %{title: "aligned"},
        %{title: "near"}
      ]

      # cosines to [1,0]: orthogonal 0.0 (< 0.4 floor → dropped), aligned 1.0, near 0.8
      source_vecs = [[0.0, 1.0], [1.0, 0.0], [0.8, 0.6]]

      ranked = Assistant.rank_by_cosine(sources, draft_vec, source_vecs)

      assert Enum.map(ranked, & &1.title) == ["aligned", "near"]
    end

    test "keeps at most the top two sources even when more clear the floor" do
      draft_vec = [1.0, 0.0, 0.0]

      sources = [%{title: "best"}, %{title: "mid"}, %{title: "low"}]

      # draft-cosines: best 1.0, mid 0.6, low 0.5 — all clear the 0.4 floor and are mutually
      # distinct, so only the ranking cap (not the floor or dedupe) can drop one.
      source_vecs = [[1.0, 0.0, 0.0], [0.6, 0.8, 0.0], [0.5, 0.0, 0.866]]

      ranked = Assistant.rank_by_cosine(sources, draft_vec, source_vecs)

      assert Enum.map(ranked, & &1.title) == ["best", "mid"]
    end

    test "drops a near-duplicate source (the same work from two URLs), keeping the distinct one" do
      draft_vec = [1.0, 0.0, 0.0]

      sources = [
        %{title: "Caliban - Wikipedia"},
        %{title: "Caliban full text"},
        %{title: "Debt"}
      ]

      # The two Caliban vectors are near-identical (content cosine ~1.0 to each other); Debt is
      # distinct. Without dedupe the duplicate would take the second slot and push Debt out.
      source_vecs = [[0.9, 0.1, 0.0], [0.89, 0.12, 0.0], [0.5, 0.0, 0.866]]

      titles = Assistant.rank_by_cosine(sources, draft_vec, source_vecs) |> Enum.map(& &1.title)

      assert "Caliban - Wikipedia" in titles
      assert "Debt" in titles
      refute "Caliban full text" in titles
    end

    test "dedupes by TITLE KEY — the same work two ways, even when their content embeddings diverge" do
      draft_vec = [1.0, 0.0, 0.0]

      sources = [
        %{title: "Caliban and the Witch — Wikipedia"},
        %{title: "Full text of Caliban and the Witch"},
        %{title: "Debt"}
      ]

      # The two Caliban vectors are NOT near-duplicates of each other (content
      # cosine ≈ 0.57, well below the 0.9 threshold), so the content-cosine branch
      # cannot collapse them — only the title-key branch can, since both titles
      # normalise to "caliban and the witch". Debt is a distinct third work.
      source_vecs = [[0.9, 0.3, 0.0], [0.6, 0.0, 0.8], [0.5, 0.0, 0.866]]

      titles = Assistant.rank_by_cosine(sources, draft_vec, source_vecs) |> Enum.map(& &1.title)

      assert "Caliban and the Witch — Wikipedia" in titles
      refute "Full text of Caliban and the Witch" in titles
      assert "Debt" in titles
    end
  end

  describe "the verbatim gate retries once before abstaining" do
    test "a block on the first draw is retried, and a clean paraphrase is served (no abstain)" do
      user = insert(:user)
      span = "the moors were cold and misty at dawn and the heather bent low over the path"
      seed_chunk(user.id, span)

      # First draw reproduces the grounding span (verbatim block); the retry — with
      # the appended paraphrase instruction — comes back clean.
      MockDialogueClient.put_responses([
        {:ok, span},
        {:ok, "You are reaching for a bleak, hushed dawn — what feeling should it carry?"}
      ])

      {:ok, result} = Assistant.respond(user.id, "what am I evoking in this opening?")

      refute result[:refused] == :verbatim
      assert result.response =~ "bleak"
    end

    test "it abstains only after the retry ALSO reproduces the grounding" do
      user = insert(:user)
      span = "the moors were cold and misty at dawn and the heather bent low over the path"
      seed_chunk(user.id, span)

      MockDialogueClient.put_responses([{:ok, span}, {:ok, span}])

      {:ok, result} = Assistant.respond(user.id, "what am I evoking here?")

      assert result.refused == :verbatim
      assert result.response =~ "won't reproduce"
    end
  end

  describe "§4e shared craft-knowledge arm (the grounding blend)" do
    test "craft folds in ALONGSIDE the author's own corpus, cited, without displacing it" do
      user = insert(:user)
      seed_chunk(user.id, "the moors were cold and misty at dawn")
      seed_craft("On Writing Well", "strip each sentence to its cleanest components")

      {:ok, result} = Assistant.respond(user.id, "How do I tighten this opening?")

      # The corpus stays PRIVILEGED — it keeps the "your corpus" badge.
      assert result.grounded_source == :corpus
      assert "the moors were cold and misty at dawn" in result.spans

      # And the shared craft principle rides alongside it, cited by source.
      assert [%{source_title: "On Writing Well", source_ref: "ref:On Writing Well"} = craft] =
               result.craft_sources

      assert craft.snippet =~ "cleanest components"

      # The craft passages reached the model, framed as shared craft knowledge.
      {:complete, prompt, _opts} = List.last(MockDialogueClient.sent())
      assert prompt =~ "SHARED writing-craft knowledge"
      assert prompt =~ "cleanest components"
      # corpus is still the privileged arm, so its framing is present too
      assert prompt =~ "author's own corpus"
    end

    test "with no corpus and no public result, a craft hit grounds the turn (source :craft), cited" do
      user = insert(:user)
      MockBraveClient.put_response({:ok, []})
      seed_craft("Bird by Bird", "take it bird by bird, one small assignment at a time")

      {:ok, result} =
        Assistant.respond(user.id, "I'm overwhelmed by the scope — how do I get started?")

      assert result.grounded_source == :craft
      assert result.spans == []
      assert result.public_sources == []
      assert [%{source_title: "Bird by Bird"}] = result.craft_sources
    end

    test "craft folds in ALONGSIDE a public-grounded turn" do
      user = insert(:user)

      MockBraveClient.put_response(
        {:ok, [%{title: "On Debt — LRB", url: "https://93.184.216.34/debt", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/debt", {:ok, @review_html})
      seed_craft("The Art of Fiction", "concrete detail earns the reader's trust")

      {:ok, result} = Assistant.respond(user.id, "Help me think through my essay on debt.")

      # public stays the primary badge; craft is an additional citation
      assert result.grounded_source == :public
      assert [%{title: "On Debt — LRB"}] = result.public_sources
      assert [%{source_title: "The Art of Fiction"}] = result.craft_sources
    end

    test "with no craft content ingested, a turn carries no craft citation (not fabricated)" do
      user = insert(:user)
      seed_chunk(user.id, "the moors were cold and misty at dawn")

      {:ok, result} = Assistant.respond(user.id, "What were the moors like?")

      assert result.grounded_source == :corpus
      assert result.craft_sources == []
    end

    test "a craft source reproduced verbatim at length abstains (the never-verbatim gate covers craft)" do
      user = insert(:user)
      # No corpus and no public result, so the turn grounds only on craft.
      MockBraveClient.put_response({:ok, []})

      # Long enough to clear the hard copyright threshold (a craft source keeps the
      # relaxed, public-style floor, so only a substantial verbatim lift is blocked).
      principle =
        "Writing improves in direct ratio to the number of things you can keep out of it that " <>
          "have no business being there, and the surest way to find those intruding words is to " <>
          "read every single sentence of your draft slowly and aloud, again and again, until the " <>
          "ear itself finally catches the clutter that the impatient eye had skimmed straight " <>
          "past without ever once stopping to notice it was there at all."

      seed_craft("On Craft", principle)

      # The model parrots the craft passage verbatim; the gate must block it exactly
      # as it blocks a verbatim lift of the author's own prose or a public source.
      # The first dialogue call is the public arm's query planning; the generation
      # call and its one retry both reproduce the craft passage, so the turn abstains.
      MockDialogueClient.put_responses([
        {:ok, "editing principle"},
        {:ok, principle},
        {:ok, principle}
      ])

      {:ok, result} =
        Assistant.respond(user.id, "What is one principle I should hold onto while editing?")

      assert result.refused == :verbatim
      assert result.grounded_source == :craft
    end
  end
end
