defmodule StacksWeb.WritingAssistantSessionControllerTest do
  use CoreWeb.ConnCase, async: false

  import Stacks.Factory

  alias Core.Repo
  alias Stacks.Accounts.Guardian
  alias Stacks.WritingAssistant.Session

  defp authed(conn, user) do
    {:ok, token, _} = Guardian.encode_and_sign(user)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  describe "GET /api/writing-assistant/sessions" do
    test "returns only the caller's own sessions", %{conn: conn} do
      user = insert(:user)
      other = insert(:user)
      mine = insert(:blog_assistant_session, user: user, topic: "post:mine")
      insert(:blog_assistant_session, user: other, topic: "post:theirs")

      conn = conn |> authed(user) |> get("/api/writing-assistant/sessions")

      assert %{"sessions" => sessions} = json_response(conn, 200)
      ids = Enum.map(sessions, & &1["id"])
      assert mine.id in ids
      # ⛔ owner scope: the other user's session must NOT appear (drop the
      # user_id filter in the context and this count reds).
      assert length(sessions) == 1
    end

    test "a signed-out request is rejected, not served", %{conn: conn} do
      conn = get(conn, "/api/writing-assistant/sessions")
      assert conn.status in [401, 403]
    end
  end

  describe "DELETE /api/writing-assistant/sessions/:id" do
    test "deletes the caller's own session (204) and it is gone", %{conn: conn} do
      user = insert(:user)
      session = insert(:blog_assistant_session, user: user, topic: "post:mine")

      conn = conn |> authed(user) |> delete("/api/writing-assistant/sessions/#{session.id}")

      assert response(conn, 204)
      refute Repo.get(Session, session.id)
    end

    test "another user's session is 404 and stays put", %{conn: conn} do
      owner = insert(:user)
      intruder = insert(:user)
      session = insert(:blog_assistant_session, user: owner, topic: "post:owner")

      conn = conn |> authed(intruder) |> delete("/api/writing-assistant/sessions/#{session.id}")

      assert %{"error" => _} = json_response(conn, 404)
      # ⛔ owner scope: the intruder's 404 must not have deleted the owner's row.
      assert Repo.get(Session, session.id)
    end
  end
end
