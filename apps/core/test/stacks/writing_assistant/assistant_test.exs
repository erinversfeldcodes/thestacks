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
  alias Stacks.WritingAssistant.{Assistant, Embedding, RetrievalLog, TurnLog}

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

  test "preconditions_met?/0 is true when every gate module is loaded" do
    assert Assistant.preconditions_met?()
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
end
