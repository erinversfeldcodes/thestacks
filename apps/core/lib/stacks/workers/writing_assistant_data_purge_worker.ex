defmodule Stacks.Workers.WritingAssistantDataPurgeWorker do
  @moduledoc """
      Purges a user's AI writing-assistant data on consent revocation —
      NOT account erasure; the user row stays. Deletes only what the grant
      collected: `op.corpus_annotations`, `op.imported_works`,
      `op.blog_assistant_sessions` (cascades to `turn_feedback` +
      `retrieval_log`), `op.embeddings`, `op.user_book_content_access`,
      `op.writing_assistant_turns`, and `op.lora_adapters` (plus the trained
      adapter weights in object storage, removed best-effort first — the adapter
      MEMORISES the corpus, so a revocation that purges the corpus must reach the
      derived copy too).
      PRESERVES `op.book_content_chunks` — the shared, non-personal corpus.
      Idempotent (`delete_all` over `user_id`); audit-logged on completion.

      Annotations are deleted before the works and embeddings they reference so
      the purge never leans on cascade ordering; the user's imported writing is
      the most sensitive text the platform holds, so revocation must reach it.
  """

  use Stacks.Worker, scope: :user, queue: :default, max_attempts: 3

  import Ecto.Query

  require Logger

  alias Core.Repo
  alias Stacks.Storage

  alias Stacks.WritingAssistant.{
    ConversationTurn,
    CorpusAnnotation,
    Embedding,
    ImportedWork,
    LoraAdapter,
    Session,
    TurnLog,
    UserBookContentAccess
  }

  @impl true
  def perform(%Oban.Job{args: %{"user_id" => user_id}}) do
    Logger.info("WritingAssistantDataPurgeWorker: purging AI data for user #{user_id}")

    {annotations, _} =
      Repo.delete_all(from a in CorpusAnnotation, where: a.user_id == ^user_id)

    {works, _} = Repo.delete_all(from w in ImportedWork, where: w.user_id == ^user_id)
    {sessions, _} = Repo.delete_all(from s in Session, where: s.user_id == ^user_id)
    {embeddings, _} = Repo.delete_all(from e in Embedding, where: e.user_id == ^user_id)

    {access, _} =
      Repo.delete_all(from a in UserBookContentAccess, where: a.user_id == ^user_id)

    {turns, _} = Repo.delete_all(from t in TurnLog, where: t.user_id == ^user_id)

    {conversation_turns, _} =
      Repo.delete_all(from c in ConversationTurn, where: c.user_id == ^user_id)

    # The trained LoRA adapter memorises the corpus (a canary repeats verbatim),
    # so a revocation that purges the corpus must also remove the derived copy —
    # both its object-storage weights (best-effort first, while the ref is still
    # on the row) and the row itself. The user row stays, so there is no cascade.
    adapter_refs =
      Repo.all(
        from a in LoraAdapter,
          where: a.user_id == ^user_id and not is_nil(a.storage_ref),
          select: a.storage_ref
      )

    adapter_artifacts = purge_adapter_artifacts(adapter_refs, user_id)
    {adapters, _} = Repo.delete_all(from a in LoraAdapter, where: a.user_id == ^user_id)

    Logger.info(
      "WritingAssistantDataPurgeWorker: purged user #{user_id} — " <>
        "annotations=#{annotations} imported_works=#{works} sessions=#{sessions} " <>
        "embeddings=#{embeddings} content_access=#{access} turns=#{turns} " <>
        "conversation_turns=#{conversation_turns} " <>
        "adapters=#{adapters} adapter_artifacts=#{adapter_artifacts}"
    )

    :ok
  end

  # Best-effort removal of the trained-adapter weights from object storage,
  # mirroring the account-deletion path; a survivor is logged and becomes
  # unattributable once the row is gone, so it is counted, never raised.
  defp purge_adapter_artifacts(refs, user_id) do
    {deleted, failed} =
      Enum.reduce(refs, {0, []}, fn ref, {ok, bad} ->
        case Storage.delete_object(ref) do
          :ok -> {ok + 1, bad}
          {:error, _reason} -> {ok, [ref | bad]}
        end
      end)

    if failed != [] do
      Logger.error(
        "WritingAssistantDataPurgeWorker: #{length(failed)} LoRA adapter artifact(s) " <>
          "survived consent-revocation purge for #{user_id} — refs: #{inspect(failed)}"
      )
    end

    deleted
  end
end
