defmodule Stacks.WritingAssistant.Craft do
  @moduledoc """
      The SHARED craft-knowledge store's ingestion path (§4e): the owner
      imports a writing-craft document and it becomes platform-wide grounding the
      assistant can retrieve and CITE for every user.

      One pipeline, mirroring the §4a `Stacks.WritingAssistant.Corpus` import but
      PLATFORM-scoped: a document's bytes are base64'd to the CPU front door's
      `/extract-document`, the returned text is chunked + embedded via the SAME
      shared `Stacks.WritingAssistant.Embedder` `/embed` path the per-user corpus
      uses, and the chunks + vectors + citation metadata are stored in
      `op.craft_knowledge`. The original bytes are DISCARDED — never persisted.

      ⛔ DATA CLASS — PLATFORM CONTENT, not per-user PII, but CONFIDENTIAL IP. There
      is no user scope here (contrast `Corpus`, every function of which runs inside
      `Scope.with_user/2`): the store is shared by all, keyed to the platform,
      outside the per-user erasure and export paths. Writing it is an owner-only
      act, gated at the controller. The owner ruled craft content is CONFIDENTIAL
      IP, so — mirroring the per-user corpus ingest — the chunk text and the
      vector are Cloak-encrypted AT REST by the schema's encrypted field types
      (`Stacks.EncryptedBinary` / `Stacks.EncryptedVector`); only the plaintext
      citation metadata is stored in the clear.

      Re-ingesting a source (same `title`) REPLACES its chunks (delete-by-title,
      then insert), so ingest is idempotent and a revised craft source supersedes
      its prior embedding rather than coexisting with it — the owner-curated,
      indexed-on-content-change posture of §4e/§6a.
  """

  require Logger

  import Ecto.Query

  alias Core.Repo
  alias Stacks.AI.Client, as: AIClient
  alias Stacks.WritingAssistant.{CraftKnowledge, Embedder}

  @embedding_version 1
  @supported_formats ~w(pdf epub docx md txt)

  @doc "The document formats the craft store can ingest."
  @spec supported_formats() :: [String.t()]
  def supported_formats, do: @supported_formats

  @doc """
      Ingest one craft document into the shared store: extract it on the CPU
      front door, chunk + embed, and store the encrypted chunks + vectors and the
      plaintext citation metadata, replacing any the source (`title`) had before.
      `content`
      is the raw bytes; `format` is one of `supported_formats/0`. The bytes are
      not persisted. `opts` may carry `:source_ref` (a citation reference stored
      alongside each chunk). Returns
      `{:ok, %{source_title: String.t(), chunks: non_neg_integer()}}`.
  """
  @spec ingest_document(String.t(), binary(), String.t(), keyword()) ::
          {:ok, %{source_title: String.t(), chunks: non_neg_integer()}} | {:error, term()}
  def ingest_document(title, content, format, opts \\ [])

  def ingest_document(title, content, format, opts) when format in @supported_formats do
    # Extraction and embedding are NETWORK calls; they run OUTSIDE any DB
    # transaction so no pooled connection is pinned for their (tens-of-seconds)
    # duration — the same connection-pinning lesson the §4a corpus import learned.
    # Only the fast row writes run inside the transaction (see persist/3).
    source_ref = Keyword.get(opts, :source_ref)

    with {:ok, %{"text" => text, "char_count" => char_count}} <-
           AIClient.call_vision("extract_document", %{
             content: Base.encode64(content),
             format: format
           }),
         :ok <- ensure_extracted(char_count),
         {:ok, embedded} <- Embedder.embed(text) do
      persist(title, source_ref, embedded)
    end
  end

  def ingest_document(_title, _content, format, _opts),
    do: {:error, {:unsupported_format, format}}

  @doc """
      The craft sources currently in the store, newest-first, each with its chunk
      count — a platform-wide read (no user scope), for the owner to confirm what
      the assistant can ground in.
  """
  @spec list_sources() :: [map()]
  def list_sources do
    Repo.all(
      from(c in CraftKnowledge,
        group_by: [c.source_title, c.source_ref],
        select: %{
          source_title: c.source_title,
          source_ref: c.source_ref,
          chunk_count: count(c.id),
          ingested_at: max(c.created_at)
        },
        order_by: [desc: max(c.created_at)]
      )
    )
  end

  # The fast DB writes for one ingest: replace the source's prior chunks, then
  # insert the fresh ones. The embed is already done, so no connection is held
  # across it. NO Scope.with_user — this is shared platform content. The schema's
  # encrypted field types Cloak-encrypt chunk_text + the vector on write (the
  # citation metadata stays plaintext); `values` is a plain float list and
  # `chunk_text` a string, exactly as the per-user corpus ingest passes them.
  defp persist(title, source_ref, %{chunks: chunks, vectors: vectors, model: model}) do
    result =
      Repo.transaction(fn ->
        Repo.delete_all(from(c in CraftKnowledge, where: c.source_title == ^title))

        chunks
        |> Enum.zip(vectors)
        |> Enum.with_index()
        |> Enum.each(fn {{{chunk_text, cstart, cend}, %{"values" => values}}, index} ->
          Repo.insert!(%CraftKnowledge{
            source_title: title,
            source_ref: source_ref,
            chunk_index: index,
            char_start: cstart,
            char_end: cend,
            chunk_text: chunk_text,
            embedding: values,
            model: model,
            embedding_version: @embedding_version
          })
        end)
      end)

    case result do
      {:ok, _} ->
        Logger.info(
          "WritingAssistant.Craft: ingested craft source #{inspect(title)} — " <>
            "#{length(chunks)} chunk(s)"
        )

        {:ok, %{source_title: title, chunks: length(chunks)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_extracted(char_count) when is_integer(char_count) and char_count > 0, do: :ok
  defp ensure_extracted(_), do: {:error, :no_text_extracted}
end
