defmodule StacksWeb.BlogAssistantControllerTest do
  use CoreWeb.ConnCase, async: false

  import Stacks.Factory

  alias Core.Repo
  alias Stacks.Accounts.Guardian
  alias Stacks.AI.MockDialogueClient
  alias Stacks.AI.TogetherClient
  alias Stacks.Discovery.MockBraveClient
  alias Stacks.GDPR.Consent
  alias Stacks.WritingAssistant.{Assistant, Embedding, MockFetcher, Session, TurnFeedback}

  defp authed(conn, user) do
    {:ok, token, _} = Guardian.encode_and_sign(user)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  # Matches the mock /embed query vector (all 0.5), so retrieval returns it.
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

  describe "POST /api/blog/posts/:id/chat" do
    test "with writing_assistant consent: streams ack, message, and done", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      seed_chunk(user.id, "the moors were cold and misty at dawn")

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{
          prompt: "What were the moors like?"
        })

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") |> List.first() =~ "text/event-stream"
      assert conn.resp_body =~ "event: ack"
      assert conn.resp_body =~ "event: message"
      assert conn.resp_body =~ "event: done"
    end

    test "a warming (cold-starting) backend streams dialogue_warming with the retry estimate",
         %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      MockDialogueClient.put_response({:error, {:dialogue_warming, 120}})
      on_exit(&MockDialogueClient.clear/0)

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{prompt: "hello"})

      assert conn.status == 200
      assert conn.resp_body =~ "event: error"
      assert conn.resp_body =~ "dialogue_warming:120"
      # Warming is recoverable, distinct from the unavailable/offline reason.
      refute conn.resp_body =~ "dialogue_unavailable"
    end

    test "with the dialogue backend unconfigured: a clean unavailable error, never a 500 or a message",
         %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")

      prev = Application.get_env(:core, :dialogue_client)
      Application.put_env(:core, :dialogue_client, nil)
      on_exit(fn -> Application.put_env(:core, :dialogue_client, prev) end)

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{prompt: "hello"})

      # The separate service being absent is a clean 200 SSE refusal — the deploy
      # still serves, the turn just reports itself unavailable.
      assert conn.status == 200
      assert conn.resp_body =~ "event: error"
      assert conn.resp_body =~ "dialogue_unavailable"
      refute conn.resp_body =~ "event: message"
    end

    test "an UNREACHABLE dialogue backend (transport error) reads as unavailable, not a transient retry",
         %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      # A configured-but-DOWN Modal: the request can't reach it. This is an
      # outage of a separate service, which must present as unavailable.
      MockDialogueClient.put_response({:error, %Finch.TransportError{reason: :econnrefused}})
      on_exit(&MockDialogueClient.clear/0)

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{prompt: "hello"})

      assert conn.status == 200
      assert conn.resp_body =~ "event: error"
      assert conn.resp_body =~ "dialogue_unavailable"
    end

    test "a 5xx FROM the dialogue service stays transient — it answered, it may recover",
         %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      # The service responded (with an error), which CAN be a passing blip — so
      # it is NOT collapsed into the unavailable state; "try again" is honest.
      MockDialogueClient.put_response({:error, {:dialogue_service_error, 503}})
      on_exit(&MockDialogueClient.clear/0)

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{prompt: "hello"})

      assert conn.status == 200
      assert conn.resp_body =~ "event: error"
      refute conn.resp_body =~ "dialogue_unavailable"
    end

    test "warmup pre-wakes the backend for a consented author (202)", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")

      conn = conn |> authed(user) |> post("/api/blog/assistant/warmup")

      assert conn.status == 202
    end

    test "warmup WITHOUT writing_assistant consent is gated (403)", %{conn: conn} do
      user = insert(:user)

      conn = conn |> authed(user) |> post("/api/blog/assistant/warmup")

      assert json_response(conn, 403)
    end

    test "a public-grounded turn streams grounded_source=public and the cited sources",
         %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      # no corpus chunk → an empty corpus falls through to the §4c public arm.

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

      html =
        "<html><body><article><p>This acclaimed review traces five thousand years of debt and " <>
          "credit, arguing that mutual obligation rather than barter built the earliest human " <>
          "economies and that money began as a unit of account for measuring those debts.</p>" <>
          "</article></body></html>"

      MockFetcher.put("https://93.184.216.34/debt", {:ok, html})

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{
          prompt: "Help me think through my essay on debt."
        })

      assert conn.status == 200
      assert conn.resp_body =~ "event: message"
      assert conn.resp_body =~ ~s("grounded_source":"public")
      assert conn.resp_body =~ "https://93.184.216.34/debt"
      assert conn.resp_body =~ "On Debt"
    end

    test "stamps the session with the dialogue model, not the shared client model",
         %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")

      conn
      |> authed(user)
      |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{prompt: "hello"})

      session = Repo.get_by(Session, user_id: user.id, status: "active")
      assert session.model == Assistant.dialogue_model()
      refute session.model == TogetherClient.model()
    end

    test "WITHOUT writing_assistant consent: 403", %{conn: conn} do
      user = insert(:user)

      conn =
        conn
        |> authed(user)
        |> post("/api/blog/posts/#{Ecto.UUID.generate()}/chat", %{prompt: "hi"})

      assert json_response(conn, 403)
    end
  end

  describe "POST /api/blog/posts/:id/feedback" do
    setup %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      %{conn: authed(conn, user), user: user}
    end

    test "rates a turn up against the author's active session", %{conn: conn, user: user} do
      session = insert(:blog_assistant_session, user: user, status: "active")

      conn =
        post(conn, "/api/blog/posts/#{Ecto.UUID.generate()}/feedback", %{
          turn_index: 0,
          rating: "up",
          comment: "Helpful."
        })

      assert %{"feedback_id" => id} = json_response(conn, 201)

      feedback = Repo.get_by(TurnFeedback, session_id: session.id)
      assert feedback.id == id
      assert feedback.rating == "up"
      assert feedback.comment == "Helpful."
    end

    test "409 when the author has no active session to rate", %{conn: conn} do
      conn =
        post(conn, "/api/blog/posts/#{Ecto.UUID.generate()}/feedback", %{
          turn_index: 0,
          rating: "up"
        })

      assert json_response(conn, 409)
    end

    test "422 on an unknown rating", %{conn: conn, user: user} do
      insert(:blog_assistant_session, user: user, status: "active")

      conn =
        post(conn, "/api/blog/posts/#{Ecto.UUID.generate()}/feedback", %{
          turn_index: 0,
          rating: "nope"
        })

      assert json_response(conn, 422)
    end

    test "400 when turn_index or rating is missing", %{conn: conn} do
      conn =
        post(conn, "/api/blog/posts/#{Ecto.UUID.generate()}/feedback", %{rating: "up"})

      assert json_response(conn, 400)
    end
  end

  test "WITHOUT writing_assistant consent: feedback is 403", %{conn: conn} do
    user = insert(:user)

    conn =
      conn
      |> authed(user)
      |> post("/api/blog/posts/#{Ecto.UUID.generate()}/feedback", %{turn_index: 0, rating: "up"})

    assert json_response(conn, 403)
  end
end
