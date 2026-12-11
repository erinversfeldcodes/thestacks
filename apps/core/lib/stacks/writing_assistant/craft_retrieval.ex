defmodule Stacks.WritingAssistant.CraftRetrieval do
  @moduledoc """
      Retrieval over the SHARED craft-knowledge store (§4e) — the third grounding
      arm beside the per-user corpus (§4a) and the public web (§4c).

      This is the PLATFORM-scoped, PLAINTEXT analogue of
      `Stacks.WritingAssistant.Retrieval`. The per-user corpus is the most
      sensitive text the platform holds, so its vectors are AES-GCM-encrypted and
      kNN runs brute-force in application memory with no index. Craft content is
      the opposite: shared, owner-curated writing-craft material, deliberately
      identical for everyone and stored in the clear. So there is:

        * NO user scope — a craft query is the same for every author; one user's
          query can never reach another user's data because there is no user data
          here, only shared platform content.
        * a persistent HNSW index — the vectors are plaintext (there is no at-rest
          objection to an index over published-for-all content), so this scores
          the query against `op.craft_knowledge` with pgvector's cosine-distance
          operator, which uses `craft_knowledge_embedding_hnsw_idx`, rather than
          decrypting and brute-forcing in memory.

      A retrieved chunk carries the CITATION METADATA a craft-grounded turn links
      back to (`source_title`, `source_ref`, span provenance): craft is platform
      content, so — unlike the private corpus — the cited span may be shown to the
      reader. The on-subject floor (`craft_subject_floor/0`) keeps an off-topic
      craft chunk from grounding every turn, the same precision posture the public
      arm holds.

      `embedding_version` is an exact-match filter: vectors produced by different
      model versions are not comparable, so only same-version rows are scored.
  """

  import Ecto.Query
  import Pgvector.Ecto.Query, only: [cosine_distance: 2]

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

      Options:

        * `:embedding_version` — only vectors of this version are scored
          (default #{@embedding_version}).
        * `:k` — how many candidates to score before the floor (default #{@default_k}).
        * `:floor` — override the on-subject cosine floor.
  """
  @spec retrieve_by_vector([float()], keyword()) :: [result()]
  def retrieve_by_vector(query_vector, opts \\ []) when is_list(query_vector) do
    version = Keyword.get(opts, :embedding_version, @embedding_version)
    k = Keyword.get(opts, :k, @default_k)
    floor = Keyword.get(opts, :floor, craft_subject_floor())
    qv = Pgvector.new(query_vector)

    CraftKnowledge
    |> where([c], c.embedding_version == ^version)
    |> order_by([c], cosine_distance(c.embedding, ^qv))
    |> limit(^k)
    |> select([c], %{
      id: c.id,
      source_title: c.source_title,
      source_ref: c.source_ref,
      chunk_index: c.chunk_index,
      char_start: c.char_start,
      char_end: c.char_end,
      chunk_text: c.chunk_text,
      distance: cosine_distance(c.embedding, ^qv)
    })
    |> Repo.all()
    |> Enum.map(fn %{distance: distance} = row ->
      row |> Map.delete(:distance) |> Map.put(:score, 1.0 - distance)
    end)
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
end
