defmodule Stacks.WritingAssistant.FeedbackTest do
  @moduledoc """
      A reader rates a turn up/down. The rating lands against the author's OWN
      active session (never one named by the caller), a bad rating or turn index
      is refused, and there is nothing to rate without an open session.
  """
  use Core.DataCase, async: true

  import Stacks.Factory

  alias Stacks.WritingAssistant.{Feedback, TurnFeedback}

  test "records an up rating against the author's active session" do
    user = insert(:user)
    session = insert(:blog_assistant_session, user: user, status: "active")

    {:ok, feedback} =
      Feedback.record(user.id, %{turn_index: 2, rating: "up", comment: "Good question."})

    assert feedback.session_id == session.id
    assert feedback.turn_index == 2
    assert feedback.rating == "up"
    assert feedback.comment == "Good question."
  end

  test "a comment is optional" do
    user = insert(:user)
    insert(:blog_assistant_session, user: user, status: "active")

    assert {:ok, feedback} = Feedback.record(user.id, %{turn_index: 0, rating: "down"})
    assert is_nil(feedback.comment)
  end

  test "an unknown rating is refused" do
    user = insert(:user)
    insert(:blog_assistant_session, user: user, status: "active")

    assert {:error, changeset} = Feedback.record(user.id, %{turn_index: 0, rating: "meh"})
    assert %{rating: _} = errors_on(changeset)
  end

  test "a negative turn index is refused" do
    user = insert(:user)
    insert(:blog_assistant_session, user: user, status: "active")

    assert {:error, changeset} = Feedback.record(user.id, %{turn_index: -1, rating: "up"})
    assert %{turn_index: _} = errors_on(changeset)
  end

  test "without an active session there is nothing to rate" do
    user = insert(:user)

    assert {:error, :no_active_session} =
             Feedback.record(user.id, %{turn_index: 0, rating: "up"})
  end

  test "the rating lands only on the caller's own session, never another author's" do
    author = insert(:user)
    own = insert(:blog_assistant_session, user: author, status: "active")
    other = insert(:blog_assistant_session, user: insert(:user), status: "active")

    {:ok, feedback} = Feedback.record(author.id, %{turn_index: 0, rating: "up"})

    assert feedback.session_id == own.id
    refute feedback.session_id == other.id
  end

  test "ratings/0 is the accepted set" do
    assert Feedback.ratings() == ["up", "down"]
    refute Repo.get_by(TurnFeedback, rating: "sideways")
  end

  test "active_session/1 returns the most recently started when two are active (a bare get_by would raise)" do
    user = insert(:user)

    _older =
      insert(:blog_assistant_session,
        user: user,
        status: "active",
        started_at: ~U[2026-01-01 00:00:00Z]
      )

    newer =
      insert(:blog_assistant_session,
        user: user,
        status: "active",
        started_at: ~U[2026-06-01 00:00:00Z]
      )

    assert Feedback.active_session(user.id).id == newer.id
  end

  test "active_session/1 returns nil when the author has no active session" do
    assert Feedback.active_session(insert(:user).id) == nil
  end
end
