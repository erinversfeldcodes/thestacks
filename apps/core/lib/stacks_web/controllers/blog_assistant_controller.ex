defmodule StacksWeb.BlogAssistantController do
  @moduledoc """
      The reader-facing chat seam: the author, editing a post, asks the writing
      assistant for help, grounded in their own corpus.

      Consent-gated on `writing_assistant`, and the response is produced by
      `Stacks.WritingAssistant.Assistant.respond/3`, which refuses to serve
      unless its preconditions are present. The reply is SSE-streamed: an `ack`
      event first (the upload stream's ack-first pattern), then the gated
      response, then `done`. The stream carries the FINAL, gated response rather
      than raw tokens — the never-verbatim and faithfulness checks need the whole
      answer, so there is nothing safe to stream before it exists.
  """
  use CoreWeb, :controller

  alias Core.Repo
  alias Stacks.Accounts.Guardian
  alias Stacks.WritingAssistant.{Assistant, ChatHistory, Feedback, Session}

  plug StacksWeb.Plugs.ConsentCheck, feature: "writing_assistant"

  def chat(conn, %{"id" => post_id, "prompt" => prompt} = params) when is_binary(prompt) do
    user = Guardian.Plug.current_resource(conn)
    session = ensure_session(user.id, post_id)
    # The author's live draft, sent by the editor with every turn (parity with
    # `nudge`). Without it the assistant answers blind — it cannot see which books
    # the draft names or what it argues. The server trusts the client's live text
    # rather than the last-saved row so unsaved edits are grounded too.
    draft = Map.get(params, "draft")

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)
      |> sse("ack", %{"post_id" => post_id})

    case Assistant.respond(user.id, prompt, draft: draft, session_id: session.id) do
      {:ok, result} ->
        # Persist the turn so returning to this draft restores the conversation.
        # Best-effort — never fails the turn the reader just saw.
        _ = ChatHistory.record(user.id, post_id, prompt, result)

        conn
        |> sse("message", message_event(result))
        |> sse("done", %{})

      {:error, reason} ->
        sse(conn, "error", %{"reason" => reason_string(reason)})
    end
  end

  def chat(conn, _params) do
    conn |> put_status(400) |> json(%{error: "a string `prompt` is required"})
  end

  # A proactive nudge: the author has typed nothing, so the request carries the
  # current `draft` and the server frames the Socratic prompt. Same gated path,
  # same stream shape as `chat/2`.
  def nudge(conn, %{"id" => post_id, "draft" => draft}) when is_binary(draft) do
    user = Guardian.Plug.current_resource(conn)
    session = ensure_session(user.id, post_id)

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)
      |> sse("ack", %{"post_id" => post_id})

    case Assistant.nudge(user.id, draft, session_id: session.id) do
      {:ok, result} ->
        conn
        |> sse("message", message_event(result))
        |> sse("done", %{})

      {:error, reason} ->
        sse(conn, "error", %{"reason" => reason_string(reason)})
    end
  end

  def nudge(conn, _params) do
    conn |> put_status(400) |> json(%{error: "a string `draft` is required"})
  end

  # A reader rates a turn up or down. Scoped to the author's own active session
  # inside `Feedback.record/2` — the path's `:id` (the post) is not the session,
  # and the session is never taken from the caller. Consent-gated like the rest
  # of the controller.
  def feedback(conn, %{"turn_index" => turn_index, "rating" => rating} = params) do
    user = Guardian.Plug.current_resource(conn)

    attrs = %{turn_index: turn_index, rating: rating, comment: Map.get(params, "comment")}

    case Feedback.record(user.id, attrs) do
      {:ok, feedback} ->
        conn |> put_status(201) |> json(%{feedback_id: feedback.id})

      {:error, :no_active_session} ->
        conn |> put_status(409) |> json(%{error: "no_active_session"})

      {:error, %Ecto.Changeset{}} ->
        conn |> put_status(422) |> json(%{error: "invalid_feedback"})
    end
  end

  def feedback(conn, _params) do
    conn |> put_status(400) |> json(%{error: "a `turn_index` and `rating` are required"})
  end

  @doc """
      The author's persisted writing-assistant conversation for one draft, so the
      editor can restore it when the draft is reopened. Consent-gated like the
      rest of the controller; the owner scope decrypts the turns on read.
  """
  def turns(conn, %{"id" => post_id}) do
    user = Guardian.Plug.current_resource(conn)
    turns = ChatHistory.list_for_post(user.id, post_id)
    json(conn, %{turns: Enum.map(turns, &turn_json/1)})
  end

  @doc """
      Pre-wake the dialogue backend. The editor calls this when an author opens
      it (consented blog-writing only — the controller's consent plug gates it),
      so the scale-to-zero model warms while they write. Fire-and-forget: always
      202, regardless of whether a backend is configured or the wake dispatched.
  """
  def warmup(conn, _params) do
    _ = Assistant.warmup()
    send_resp(conn, 202, "")
  end

  defp turn_json(turn) do
    %{
      "prompt" => turn.prompt,
      "response" => turn.response,
      "grounded" => turn.grounded,
      "grounded_source" => turn.grounded_source,
      "refused" => turn.refused,
      "public_sources" => Map.get(turn.public_sources || %{}, "items", [])
    }
  end

  defp message_event(result) do
    %{
      "response" => result.response,
      "spans" => result.spans,
      "refused" => result[:refused],
      "grounded" => result[:grounded],
      # §4c/§4e: which arm grounded the turn (`corpus` / `public` / `craft` /
      # `none`), the public sources (title + link + search snippet — never the
      # fetched body) the UI renders Perplexity-style, and the §4e SHARED craft
      # citations (title + ref + the cited span — craft is platform content, so
      # the span may be shown).
      "grounded_source" => result[:grounded_source],
      "public_sources" => public_sources_json(result[:public_sources]),
      "craft_sources" => craft_sources_json(result[:craft_sources])
    }
  end

  defp public_sources_json(sources) when is_list(sources) do
    Enum.map(sources, fn s ->
      %{"title" => s.title, "url" => s.url, "snippet" => s.snippet}
    end)
  end

  defp public_sources_json(_), do: []

  defp craft_sources_json(sources) when is_list(sources) do
    Enum.map(sources, fn s ->
      %{"source_title" => s.source_title, "source_ref" => s.source_ref, "snippet" => s.snippet}
    end)
  end

  defp craft_sources_json(_), do: []

  defp sse(conn, event, data) do
    {:ok, conn} = chunk(conn, "event: #{event}\ndata: #{Jason.encode!(data)}\n\n")
    conn
  end

  # Get-or-create the author's active session; its topic records which post the
  # exchange was opened from. The schema carries no turn text, so no corpus text
  # is persisted here — the turns live only in the stream.
  #
  # Reads through `Feedback.active_session/1`, the single duplicate-tolerant
  # reader: "one active session per author" is not DB-enforced, so a concurrent
  # open (two tabs, a double-submit) can leave two rows and a bare `get_by/2`
  # would raise `Ecto.MultipleResultsError`; it takes the most recently started.
  defp ensure_session(user_id, post_id) do
    case Feedback.active_session(user_id) do
      nil ->
        Repo.insert!(%Session{
          user_id: user_id,
          status: "active",
          topic: "post:#{post_id}",
          model: Assistant.dialogue_model(),
          started_at: DateTime.utc_now()
        })

      session ->
        session
    end
  end

  defp reason_string({:budget_exceeded, limit}), do: "budget_exceeded:#{limit}"

  # The GPU is cold-starting: a RECOVERABLE wait, not an outage. Carry the retry
  # estimate so the editor counts down to it rather than showing "offline".
  defp reason_string({:dialogue_warming, seconds}), do: "dialogue_warming:#{seconds}"

  # An UNREACHABLE dialogue backend — a transport error (connection refused, DNS,
  # a dropped/closed socket, a hung request) or an open circuit — is an OUTAGE of
  # a separate service, not a transient hiccup of this one. Collapse these to the
  # same `dialogue_unavailable` reason the unconfigured case uses, so the reader
  # is told the truth ("isn't available right now") rather than a misleading
  # "try again in a moment". A 5xx with a body (`:dialogue_service_error`) is the
  # service answering-but-failing, which CAN be transient, so it is left alone.
  defp reason_string(%Finch.TransportError{}), do: "dialogue_unavailable"
  defp reason_string(%Mint.TransportError{}), do: "dialogue_unavailable"

  defp reason_string(reason)
       when reason in [:circuit_open, :timeout, :closed, :econnrefused, :nxdomain],
       do: "dialogue_unavailable"

  defp reason_string(reason) when is_binary(reason), do: reason
  defp reason_string(reason) when is_atom(reason), do: Atom.to_string(reason)
  # Any other shape (e.g. a parsed upstream error map) must not be rendered raw
  # into the stream, and must never crash the handler as `to_string/1` did.
  defp reason_string(_reason), do: "upstream_error"
end
