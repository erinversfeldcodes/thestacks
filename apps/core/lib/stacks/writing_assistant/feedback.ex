defmodule Stacks.WritingAssistant.Feedback do
  @moduledoc """
      A reader's up/down rating of one writing-assistant turn.

      Consent-gated at the route (`writing_assistant`); this context resolves the
      author's OWN active session and records the rating against a turn index, so
      a rating can never be aimed at another author's session — the session id is
      put on the changeset from the looked-up session, never taken from the
      caller. The optional free-text `comment` is the author's own words.

      GDPR: `op.turn_feedback` (FK `session_id` -> op.blog_assistant_sessions,
      ON DELETE CASCADE). Erased on account deletion by the session's `user_id`
      CASCADE and on `writing_assistant` consent revocation by
      `Stacks.Workers.WritingAssistantDataPurgeWorker` (it deletes the sessions;
      the cascade reaches here). Exported under `writing_assistant_feedback`
      (`GDPR.Export`). The warehouse staging keeps `comment` OUT
      (`stg_turn_feedback` drops it); `rating` and `turn_index` are bounded
      metadata.
  """

  import Ecto.Changeset

  alias Core.Repo
  alias Stacks.WritingAssistant.{Session, TurnFeedback}

  @ratings ~w(up down)

  @doc "The ratings a reader may give a turn."
  @spec ratings() :: [String.t()]
  def ratings, do: @ratings

  @doc """
      Record `user_id`'s rating of a turn in their active session. Returns
      `{:error, :no_active_session}` when the author has no open session (nothing
      to rate), or `{:error, changeset}` for a missing/invalid rating or turn
      index. `attrs` carries `:turn_index`, `:rating` and an optional `:comment`.
  """
  @spec record(binary(), map()) ::
          {:ok, TurnFeedback.t()}
          | {:error, :no_active_session}
          | {:error, Ecto.Changeset.t()}
  def record(user_id, attrs) when is_binary(user_id) do
    case active_session(user_id) do
      nil ->
        {:error, :no_active_session}

      session ->
        %TurnFeedback{}
        |> cast(attrs, [:turn_index, :rating, :comment])
        |> put_change(:session_id, session.id)
        |> validate_required([:turn_index, :rating])
        |> validate_inclusion(:rating, @ratings)
        |> validate_number(:turn_index, greater_than_or_equal_to: 0)
        |> foreign_key_constraint(:session_id)
        |> Repo.insert()
    end
  end

  defp active_session(user_id) do
    Repo.get_by(Session, user_id: user_id, status: "active")
  end
end
