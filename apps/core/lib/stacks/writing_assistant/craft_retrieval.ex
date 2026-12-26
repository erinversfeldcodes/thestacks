defmodule Stacks.WritingAssistant.CraftRetrieval do
  @moduledoc """
      Retrieval over the SHARED craft-knowledge store (§4e) — the third grounding
      arm beside the per-user corpus (§4a) and the public web (§4c).

      The owner ruled craft content is CONFIDENTIAL IP, so this store is encrypted
      at rest exactly like the per-user corpus (§4b.2): the vector and chunk text
      are Cloak AES-GCM-encrypted. An ANN index over ciphertext buys nothing, so —
      mirroring `Stacks.WritingAssistant.Retrieval` — kNN runs BRUTE-FORCE in
      application memory: a query decrypts the craft candidate vectors, scores each
      against the query vector by cosine similarity, keeps the top k, and only
      those survivors then have their chunk text decrypted for prompt assembly.

      It stays PLATFORM-scoped — the opposite of the per-user corpus on that axis:

        * NO user scope — a craft query is the same for every author; one user's
          query can never reach another user's data because there is no user data
          here, only shared (encrypted) platform content.
        * encryption is for the OWNER'S IP AT REST, not per-user privacy — the
          store is outside the per-user erasure path and a user's export.

      A retrieved chunk carries the CITATION METADATA a craft-grounded turn links
      back to (`source_title`, `source_ref`, span provenance), which is stored in
      the CLEAR: craft is platform content, so — unlike a reader's private corpus —
      the cited span may be shown to the reader. The on-subject floor
      (`craft_subject_floor/0`) keeps an off-topic craft chunk from grounding every
      turn, the same precision posture the public arm holds.

      The trade (as §4b.2 for the per-user corpus): in-app kNN brute-forces the
      whole craft library per query — fine for a bounded owner library, a scale
      concern to revisit (ANN-on-quantized, the recorded fallback) if it grows
      large.

      `embedding_version` is an exact-match filter: vectors produced by different
      model versions are not comparable, so only same-version rows are scored.
  """

  import Ecto.Query

  require Logger

  alias Core.Repo
  alias Stacks.AI.Client, as: AIClient
  alias Stacks.WritingAssistant.CraftKnowledge

  @model "bge-m3"
  @embedding_version 1
  @default_k 3

  # The minimum cosine similarity to the query for a craft chunk to ground a
  # turn. Craft knowledge is always consulted (it is relevant to any coaching
  # turn), so without a floor an unrelated principle would be pulled into every
  # answer; this mirrors the public arm's on-subject floor. Tune against the
  # retrieval eval.
  @craft_subject_floor 0.4

  @type result :: %{
          id: binary(),
          score: float(),
          chunk_text: String.t(),
          source_title: String.t(),
          source_ref: String.t() | nil,
          chunk_index: integer() | nil,
          char_start: integer() | nil,
          char_end: integer() | nil
        }

  @doc "The on-subject cosine floor a craft chunk must clear to ground a turn (config-overridable)."
  @spec craft_subject_floor() :: float()
  def craft_subject_floor,
    do: Application.get_env(:core, :craft_subject_floor, @craft_subject_floor)

  @doc """
      Embed `query` on the shared `/embed` front door (the same path the per-user
      corpus uses) and return the nearest craft chunks. Degrades to `[]` on an
      embed failure — a craft-grounding miss is never a reason to crash the turn.

      Prefer `retrieve_by_vector/2` from a caller that has already embedded the
      query (the assistant embeds once and grounds every arm from that vector).
  """
  @spec retrieve(String.t(), keyword()) :: [result()]
  def retrieve(query, opts \\ []) when is_binary(query) do
    case embed(query) do
      {:ok, vector} -> retrieve_by_vector(vector, opts)
      :error -> []
    end
  end

  @doc """
      Return the top craft chunks nearest `query_vector`, each with its citation
      metadata, dropping any below the on-subject floor.

      The craft vectors are encrypted, so there is no ANN index to query: this
      decrypts the same-version candidate vectors and scores them by cosine in app
      memory (in-app kNN, mirroring the per-user corpus), then decrypts the chunk
      text of the surviving top-k only.

      Options:

        * `:embedding_version` — only vectors of this version are scored
          (default #{@embedding_version}).
        * `:k` — how many candidates to keep before the floor (default #{@default_k}).
        * `:floor` — override the on-subject cosine floor.
  """
  @spec retrieve_by_vector([float()], keyword()) :: [result()]
  def retrieve_by_vector(query_vector, opts \\ []) when is_list(query_vector) do
    version = Keyword.get(opts, :embedding_version, @embedding_version)
    k = Keyword.get(opts, :k, @default_k)
    floor = Keyword.get(opts, :floor, craft_subject_floor())

    # Scoring pass: pull the same-version candidates and their vectors ONLY (the
    # vector decrypts on load; chunk_text is NOT selected here, so it is not
    # decrypted for every candidate). Score in memory and keep the top k.
    scored =
      CraftKnowledge
      |> where([c], c.embedding_version == ^version)
      |> select([c], %{id: c.id, embedding: c.embedding})
      |> Repo.all()
      |> Enum.map(fn %{id: id, embedding: vector} -> {id, cosine(query_vector, vector)} end)
      |> Enum.sort_by(&elem(&1, 1), :desc)
      |> Enum.take(k)

    hydrate(scored, floor)
  end

  # Decrypt the chunk text and load the plaintext citation metadata for the
  # surviving top-k only, then drop anything below the on-subject floor.
  defp hydrate([], _floor), do: []

  defp hydrate(scored, floor) do
    ids = Enum.map(scored, &elem(&1, 0))
    score_of = Map.new(scored)

    CraftKnowledge
    |> where([c], c.id in ^ids)
    |> select([c], %{
      id: c.id,
      source_title: c.source_title,
      source_ref: c.source_ref,
      chunk_index: c.chunk_index,
      char_start: c.char_start,
      char_end: c.char_end,
      chunk_text: c.chunk_text
    })
    |> Repo.all()
    |> Enum.map(&Map.put(&1, :score, Map.fetch!(score_of, &1.id)))
    |> Enum.filter(&(&1.score >= floor))
    |> Enum.sort_by(& &1.score, :desc)
  end

  defp embed(query) do
    case AIClient.call_vision("embed", %{texts: [query], model: @model}) do
      {:ok, %{"vectors" => [%{"values" => vector} | _]}} -> {:ok, vector}
      _ -> :error
    end
  rescue
    # A vision outage — or an unset service URL — degrades to no craft grounding,
    # never a crash after the turn's ack (the embed call RAISES on a malformed or
    # empty URL rather than returning).
    e ->
      Logger.warning("craft retrieval embed failed, no craft grounding: #{Exception.message(e)}")
      :error
  end

  # Exact cosine similarity between two equal-length float lists, in app memory —
  # the same brute-force scoring the per-user corpus uses over decrypted vectors.
  defp cosine(a, b), do: cosine(a, b, 0.0, 0.0, 0.0)

  defp cosine([x | xs], [y | ys], dot, norm_a, norm_b),
    do: cosine(xs, ys, dot + x * y, norm_a + x * x, norm_b + y * y)

  defp cosine([], [], dot, norm_a, norm_b) do
    denom = :math.sqrt(norm_a) * :math.sqrt(norm_b)
    if denom == 0.0, do: 0.0, else: dot / denom
  end
end
