defmodule Stacks.WritingAssistant.Sessions do
  @moduledoc """
  Reading and deleting the author's OWN writing-assistant sessions (US-12.2.2).

  A session row (`op.blog_assistant_sessions`) carries only METADATA — status,
  topic, model, started_at — never prompt or response TEXT (the conversation is
  not persisted server-side). Deleting one cascades its `turn_feedback` and
  session-scoped `retrieval_log` rows (the session-FK `on_delete: :delete_all`);
  the USER-level `writing_assistant_turns` metrics log is hash-only (no text) and
  is kept, exactly as the generic GDPR purge keeps it.

  Deletion is OWNER-SCOPED and deliberately does NOT require the
  `writing_assistant` consent: a user who revoked consent must still be able to
  clear the residue this surface manages.
  """

  import Ecto.Query

  alias Core.Repo
  alias Stacks.WritingAssistant.Session

  @doc "The caller's sessions, newest first, as a text-free summary (+ a feedback count)."
  @spec list_for_user(binary()) :: [map()]
  def list_for_user(user_id) do
    Repo.all(
      from(s in Session,
        where: s.user_id == ^user_id,
        order_by: [desc: s.started_at],
        select: %{
          id: s.id,
          started_at: s.started_at,
          topic: s.topic,
          model: s.model,
          feedback_count:
            fragment(
              "(SELECT count(*) FROM op.turn_feedback tf WHERE tf.session_id = ?)",
              s.id
            )
        }
      )
    )
  end

  @doc """
  Delete one of the caller's own sessions (cascades its feedback + retrieval log).
  Returns `{:error, :not_found}` for a missing session OR one owned by someone
  else — the two are indistinguishable to the caller, by design.
  """
  @spec delete_for_user(binary(), binary()) :: {:ok, Session.t()} | {:error, :not_found}
  def delete_for_user(session_id, user_id) do
    with {:ok, _} <- Ecto.UUID.cast(session_id),
         session when not is_nil(session) <-
           Repo.get_by(Session, id: session_id, user_id: user_id) do
      Repo.delete(session)
    else
      _ -> {:error, :not_found}
    end
  end
end
