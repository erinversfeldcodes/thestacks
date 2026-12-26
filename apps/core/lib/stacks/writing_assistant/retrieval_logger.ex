defmodule Stacks.WritingAssistant.RetrievalLogger do
  @moduledoc """
      What a writing-assistant RETRIEVAL did — never what it retrieved.

      ⛔ NO CORPUS TEXT, NO QUERY, BY CONSTRUCTION. A retrieval runs over the
      author's own private writing; §4b requires that corpus kept "out of logs,
      traces, caches, event_log, audit, warehouse". So a row records only
      METADATA about the retrieval: which of the author's own embedding rows were
      nearest (their ids), the cosine scores, the turn index, and the time. The
      retrieved SPAN TEXT and the author's QUERY are never written — `persist/2`
      does not cast the `:query` column, so it stays null however a caller framed
      the turn, and the §4b dbt staging drops that column from the warehouse
      regardless.

      Same deliberate posture as `Stacks.WritingAssistant.TurnLog` (hash +
      metadata, no corpus text). The schema itself is proto-generated
      (`Stacks.WritingAssistant.RetrievalLog`); this is the hand-written writer
      beside it, so the write path can refuse to carry the query.

      Emits one telemetry event per retrieval, `[:stacks, :writing_assistant,
      :retrieval]`, tagged by whether anything was found (`grounded`) — the count
      a grounded-rate / drift reading is taken from. The telemetry fires on EVERY
      retrieval; the row is persisted only when the turn runs inside a session
      (the chat/nudge path threads its id). An ungrounded retrieval is a real,
      counted outcome: a vision/embed outage or an empty corpus lands here as
      grounded=false with no span, which is the signal, not an error to hide.

      GDPR: SESSION-scoped (FK `session_id` -> op.blog_assistant_sessions,
      ON DELETE CASCADE). Erased on account deletion by that session's own
      `user_id` CASCADE — the user row goes, its sessions go, these rows go — and
      on `writing_assistant` consent revocation by
      `Stacks.Workers.WritingAssistantDataPurgeWorker`, which deletes the
      sessions and lets the cascade reach here. Kept OUT of the data export:
      derived retrieval diagnostics carrying no corpus text, the same justified
      exclusion as op.writing_assistant_turns, still erasure-reachable both ways.
      Never serialised to event_log, audit, or the warehouse's free-text columns.
  """

  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Core.Repo
  alias Stacks.WritingAssistant.RetrievalLog

  require Logger

  @telemetry_event [:stacks, :writing_assistant, :retrieval]

  @type result :: %{optional(atom()) => any(), id: binary(), score: float()}

  @doc """
      Record one retrieval. ALWAYS emits the retrieval telemetry (tagged by
      whether a span was found); persists an `op.retrieval_log` row only when a
      `session_id` is given. Best-effort on the write — a logging failure never
      changes the turn the reader saw, so it rescues and returns `:error`.

      `results` is the retrieval output (maps carrying `:id` and `:score`); only
      the ids and scores are kept, never the chunk text they also carry.
  """
  @spec record(binary() | nil, [result()]) :: {:ok, RetrievalLog.t()} | :ok | :error
  def record(session_id, results) when is_list(results) do
    span_count = length(results)

    :telemetry.execute(@telemetry_event, %{count: 1, spans: span_count}, %{
      grounded: to_string(span_count > 0)
    })

    if is_nil(session_id), do: :ok, else: persist(session_id, results)
  end

  # ⛔ `:query` is DELIBERATELY ABSENT from the permitted cast list. The column
  # exists in the proto schema and the §4b dbt exclusion drops it from the
  # warehouse, but the author's prompt must never reach the row in the first
  # place — so the writer cannot be made to carry it by any caller.
  defp persist(session_id, results) do
    %RetrievalLog{}
    |> cast(
      %{
        session_id: session_id,
        turn_index: next_turn_index(session_id),
        retrieved_ids: Enum.map(results, & &1.id),
        scores: Enum.map(results, & &1.score)
      },
      [:session_id, :turn_index, :retrieved_ids, :scores]
    )
    |> validate_required([:session_id])
    |> foreign_key_constraint(:session_id)
    |> Repo.insert()
    |> case do
      {:ok, row} -> {:ok, row}
      {:error, _changeset} -> :error
    end
  rescue
    e ->
      Logger.warning("writing-assistant retrieval log failed: #{Exception.message(e)}")
      :error
  end

  defp next_turn_index(session_id) do
    Repo.aggregate(from(r in RetrievalLog, where: r.session_id == ^session_id), :count)
  end
end
