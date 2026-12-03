defmodule StacksWeb.WritingAssistantSessionController do
  @moduledoc """
  The author's own writing-assistant sessions (US-12.2.2): list + delete.

  Authenticated and owner-scoped, and deliberately NOT behind the
  `writing_assistant` ConsentCheck — a user who revoked consent must still be
  able to see and delete the residue. The list carries metadata + a feedback
  COUNT only, never prompt/response text (none is stored server-side), matching
  the hash-only contract of the turn log.
  """

  use CoreWeb, :controller

  alias Stacks.Accounts.Guardian
  alias Stacks.WritingAssistant.Sessions

  @doc "GET /api/writing-assistant/sessions — the caller's own sessions."
  def index(conn, _params) do
    user = Guardian.Plug.current_resource(conn)
    json(conn, %{sessions: Enum.map(Sessions.list_for_user(user.id), &render_session/1)})
  end

  @doc "DELETE /api/writing-assistant/sessions/:id — delete one of the caller's sessions."
  def delete(conn, %{"id" => id}) do
    user = Guardian.Plug.current_resource(conn)

    case Sessions.delete_for_user(id, user.id) do
      {:ok, _session} ->
        send_resp(conn, :no_content, "")

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "session not found"})
    end
  end

  defp render_session(s) do
    %{
      id: s.id,
      started_at: s.started_at,
      topic: s.topic,
      model: s.model,
      feedback_count: s.feedback_count
    }
  end
end
