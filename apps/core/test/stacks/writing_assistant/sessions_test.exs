defmodule Stacks.WritingAssistant.SessionsTest do
  @moduledoc """
      The author manages their OWN writing-assistant sessions (US-12.2.2): the
      list is their sessions only, newest first, with a feedback count and NO
      prompt/response text; deleting one is owner-scoped and cascades its
      feedback; a session owned by someone else — or a malformed id — is
      `:not_found`, never a crash or another user's data.
  """
  use Core.DataCase, async: true

  import Stacks.Factory
  import Ecto.Query

  alias Stacks.WritingAssistant.{Session, Sessions, TurnFeedback}

  describe "list_for_user/1" do
    test "returns only the caller's sessions, newest first, with a text-free summary" do
      user = insert(:user)
      other = insert(:user)

      older =
        insert(:blog_assistant_session, user: user, started_at: ~U[2026-01-01 00:00:00.000000Z])

      newer =
        insert(:blog_assistant_session, user: user, started_at: ~U[2026-02-01 00:00:00.000000Z])

      insert(:blog_assistant_session, user: other)
      insert(:turn_feedback, session: older)
      insert(:turn_feedback, session: older)

      result = Sessions.list_for_user(user.id)

      assert Enum.map(result, & &1.id) == [newer.id, older.id]
      older_row = Enum.find(result, &(&1.id == older.id))
      assert older_row.feedback_count == 2
      # No prompt/response/text ever leaves this surface.
      refute Map.has_key?(older_row, :prompt)
      refute Map.has_key?(older_row, :body)
    end
  end

  describe "delete_for_user/2" do
    test "deletes the owner's session and cascades its feedback" do
      user = insert(:user)
      session = insert(:blog_assistant_session, user: user)
      insert(:turn_feedback, session: session)

      assert {:ok, _} = Sessions.delete_for_user(session.id, user.id)
      refute Repo.get(Session, session.id)
      assert Repo.all(from(f in TurnFeedback, where: f.session_id == ^session.id)) == []
    end

    test "refuses to delete another user's session" do
      user = insert(:user)
      other = insert(:user)
      session = insert(:blog_assistant_session, user: other)

      assert {:error, :not_found} = Sessions.delete_for_user(session.id, user.id)
      assert Repo.get(Session, session.id)
    end

    test "a malformed id is not_found, not a crash" do
      user = insert(:user)
      assert {:error, :not_found} = Sessions.delete_for_user("not-a-uuid", user.id)
    end
  end
end
