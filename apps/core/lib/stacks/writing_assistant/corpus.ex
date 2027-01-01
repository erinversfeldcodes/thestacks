defmodule Stacks.WritingAssistant.Corpus do
  @moduledoc """
      The author's OWN writing corpus: importing unpublished documents and
      annotating them.

      IMPORT: a document's bytes are base64'd straight to the CPU front door's
      `/extract-document`, the returned text is chunked + embedded via the shared
      `Stacks.WritingAssistant.Embedder`, and the original bytes are DISCARDED —
      never persisted. The only retention surface is the encrypted chunks in
      op.embeddings and the op.imported_works metadata row (whose title is
      Cloak-encrypted; `source_sha256` is a content digest, not the content).

      ANNOTATION: a first-class `op.corpus_annotations` row targets exactly one of
      a work or a chunk (DB XOR), carrying tags, an exemplar-quality score, a
      `do_not_retrieve` redaction flag (enforced at the retrieval seam), and
      an encrypted free-text note.

      Everything here is PERSONAL, under the `writing_assistant` consent: erased on
      account deletion (FK cascade) and on consent revocation (the purge worker),
      and included in export — all wired at the schema substrate.
  """

  require Logger

  import Ecto.Query

  alias Core.Repo
  alias Stacks.AI.Client, as: AIClient
  alias Stacks.Scope
  alias Stacks.WritingAssistant.{CorpusAnnotation, Embedder, Embedding, ImportedWork}

  @supported_formats ~w(pdf epub docx md txt)

  @doc "The document formats the corpus can ingest."
  @spec supported_formats() :: [String.t()]
  def supported_formats, do: @supported_formats

  @doc """
      Import one document for a user: extract it on the CPU front door, chunk +
      embed + store the encrypted chunks, and record the work. `content` is the
      raw bytes; `format` is one of `supported_formats/0`. The bytes are not
      persisted. Returns `{:ok, %{work: ImportedWork.t(), chunks: non_neg_integer}}`.
  """
  @spec import_document(Ecto.UUID.t(), String.t(), binary(), String.t()) ::
          {:ok, %{work: ImportedWork.t(), chunks: non_neg_integer()}} | {:error, term()}
  def import_document(user_id, title, content, format) when format in @supported_formats do
    # Extraction and embedding are NETWORK calls; they run OUTSIDE the user scope
    # so no DB connection is pinned for their (tens-of-seconds) duration — the
    # connection-pinning timeout that otherwise 500s any non-trivial import. Only
    # the fast row writes run inside `Scope.with_user/2` (see `persist_work/6`).
    with {:ok, %{"text" => text, "char_count" => char_count}} <-
           AIClient.call_vision("extract_document", %{
             content: Base.encode64(content),
             format: format
           }),
         :ok <- ensure_extracted(char_count),
         {:ok, embedded} <- Embedder.embed(text) do
      persist_work(user_id, title, format, content, char_count, embedded)
    end
  end

  def import_document(_user_id, _title, _content, format),
    do: {:error, {:unsupported_format, format}}

  # The fast DB writes for one import: create the work row and persist its
  # pre-computed embeddings, under the user scope. The embed is already done in
  # import_document/4, so no DB connection is ever held across it.
  defp persist_work(user_id, title, format, content, char_count, embedded) do
    Scope.with_user(user_id, fn ->
      with {:ok, work} <- create_work(user_id, title, format, content),
           {:ok, chunks} <-
             Embedder.write_embeddings(
               "imported_work",
               work.id,
               user_id,
               %{title: title, shelf: nil, date: work.imported_at},
               embedded
             ) do
        Logger.info(
          "WritingAssistant.Corpus: imported #{format} for user #{user_id} — " <>
            "#{char_count} chars, #{chunks} chunk(s)"
        )

        {:ok, %{work: work, chunks: chunks}}
      end
    end)
  end

  @doc """
  The caller's imported works, newest first, with a chunk count. The title
  decrypts for the owner (it is `EncryptedBinary`); the user scope keeps every
  row the caller's own.
  """
  @spec list_works(Ecto.UUID.t()) :: [map()]
  def list_works(user_id) do
    Scope.with_user(user_id, fn ->
      works =
        Repo.all(
          from(w in ImportedWork,
            where: w.user_id == ^user_id,
            order_by: [desc: w.imported_at]
          )
        )

      counts =
        from(e in Embedding,
          where: e.user_id == ^user_id and e.source_type == "imported_work",
          group_by: e.source_id,
          select: {e.source_id, count(e.id)}
        )
        |> Repo.all()
        |> Map.new()

      work_annotations =
        from(a in CorpusAnnotation, where: a.user_id == ^user_id and not is_nil(a.work_id))
        |> Repo.all()
        |> Map.new(fn a -> {a.work_id, a} end)

      Enum.map(works, fn w ->
        annotation = Map.get(work_annotations, w.id)

        %{
          id: w.id,
          title: w.title,
          source_format: w.source_format,
          imported_at: w.imported_at,
          chunk_count: Map.get(counts, w.id, 0),
          tags: annotation_field(annotation, :tags, []),
          exemplar_quality: annotation_field(annotation, :exemplar_quality, nil),
          do_not_retrieve: annotation_field(annotation, :do_not_retrieve, false),
          note: annotation_field(annotation, :note, nil)
        }
      end)
    end)
  end

  @doc """
  The chunks of ONE of the caller's works, in order, each with any annotation
  (tags / exemplar_quality / do_not_retrieve / note). The chunk text and the note
  decrypt for the owner; the work scope keeps every row the caller's own.
  """
  @spec list_chunks(Ecto.UUID.t(), Ecto.UUID.t()) :: [map()]
  def list_chunks(user_id, work_id) do
    Scope.with_user(user_id, fn ->
      chunks =
        Repo.all(
          from(e in Embedding,
            where:
              e.user_id == ^user_id and e.source_type == "imported_work" and
                e.source_id == ^work_id,
            order_by: [asc: e.chunk_index]
          )
        )

      annotations =
        from(a in CorpusAnnotation,
          where: a.user_id == ^user_id and not is_nil(a.embedding_id)
        )
        |> Repo.all()
        |> Map.new(fn a -> {a.embedding_id, a} end)

      Enum.map(chunks, fn c -> chunk_summary(c, Map.get(annotations, c.id)) end)
    end)
  end

  defp chunk_summary(chunk, annotation) do
    %{
      id: chunk.id,
      chunk_index: chunk.chunk_index,
      chunk_text: chunk.chunk_text,
      char_start: chunk.char_start,
      char_end: chunk.char_end,
      tags: annotation_field(annotation, :tags, []),
      exemplar_quality: annotation_field(annotation, :exemplar_quality, nil),
      do_not_retrieve: annotation_field(annotation, :do_not_retrieve, false),
      note: annotation_field(annotation, :note, nil)
    }
  end

  defp annotation_field(nil, _key, default), do: default
  defp annotation_field(annotation, key, _default), do: Map.get(annotation, key)

  @doc "Annotate a whole imported work (tags, exemplar_quality, do_not_retrieve, note)."
  @spec annotate_work(Ecto.UUID.t(), Ecto.UUID.t(), map()) ::
          {:ok, CorpusAnnotation.t()} | {:error, term()}
  def annotate_work(user_id, work_id, attrs) do
    if owns?(ImportedWork, user_id, work_id) do
      annotate(user_id, [work_id: work_id, embedding_id: nil], attrs)
    else
      {:error, :not_found}
    end
  end

  @doc "Annotate a single chunk (an op.embeddings row)."
  @spec annotate_chunk(Ecto.UUID.t(), Ecto.UUID.t(), map()) ::
          {:ok, CorpusAnnotation.t()} | {:error, term()}
  def annotate_chunk(user_id, embedding_id, attrs) do
    if owns?(Embedding, user_id, embedding_id) do
      annotate(user_id, [work_id: nil, embedding_id: embedding_id], attrs)
    else
      {:error, :not_found}
    end
  end

  # Reject annotating a work/chunk that is not the caller's: otherwise the
  # annotation is an orphan the owner never sees (reads are user-scoped) and the
  # "non-owner rejected" contract goes unmet. A malformed id is not-found too.
  defp owns?(schema, user_id, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        from(r in schema, where: r.user_id == ^user_id and r.id == ^uuid) |> Repo.exists?()

      :error ->
        false
    end
  end

  defp annotate(user_id, target, attrs) do
    Scope.with_user(user_id, fn ->
      # Idempotent: one annotation per target. Replacing (not appending) is what
      # makes a toggle UI correct — flipping `do_not_retrieve` OFF must actually
      # un-redact, which an append-only history (an old `true` row still present
      # at the retrieval seam) would silently defeat.
      delete_existing_annotation(user_id, target)

      annotation =
        Repo.insert!(%CorpusAnnotation{
          user_id: user_id,
          work_id: target[:work_id],
          embedding_id: target[:embedding_id],
          tags: Map.get(attrs, :tags, []),
          exemplar_quality: Map.get(attrs, :exemplar_quality),
          do_not_retrieve: Map.get(attrs, :do_not_retrieve, false),
          note: Map.get(attrs, :note)
        })

      {:ok, annotation}
    end)
  end

  defp delete_existing_annotation(user_id, work_id: work_id, embedding_id: nil) do
    from(a in CorpusAnnotation, where: a.user_id == ^user_id and a.work_id == ^work_id)
    |> Repo.delete_all()
  end

  defp delete_existing_annotation(user_id, work_id: nil, embedding_id: embedding_id) do
    from(a in CorpusAnnotation, where: a.user_id == ^user_id and a.embedding_id == ^embedding_id)
    |> Repo.delete_all()
  end

  defp ensure_extracted(char_count) when is_integer(char_count) and char_count > 0, do: :ok
  defp ensure_extracted(_), do: {:error, :no_text_extracted}

  defp create_work(user_id, title, format, content) do
    sha = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

    {:ok,
     Repo.insert!(%ImportedWork{
       user_id: user_id,
       title: title,
       source_format: format,
       source_sha256: sha,
       imported_at: DateTime.utc_now()
     })}
  end
end
