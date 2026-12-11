defmodule Stacks.WritingAssistant.CraftRetrievalTest do
  @moduledoc """
      The SHARED craft retrieval arm (§4e) — the platform-scoped analogue of the
      per-user corpus retrieval. The craft vectors are Cloak-encrypted at rest
      (confidential owner IP), so — like the per-user corpus — kNN runs in app
      memory over the decrypted vectors, with no ANN index. What is proven here:

        * ranking — the nearest craft chunk comes first, with the CITATION
          metadata a craft-grounded turn links back to (source title/ref, span);
        * on-subject floor — an off-topic craft chunk is dropped, so craft does
          not ground a turn it has no bearing on (drop the floor and this reds);
        * NO user scope — the store is shared, so retrieval is keyed only to the
          query, never to a user;
        * version — only same-version vectors are scored;
        * the `/embed` entrypoint — `retrieve/2` embeds the query on the shared
          front door, then runs the same in-app kNN.
  """
  use Core.DataCase, async: false

  alias Core.Repo
  alias Stacks.WritingAssistant.{CraftKnowledge, CraftRetrieval}

  @version 1

  # A unit vector on axis `i` of 1024-space: cosine with the same axis is 1.0,
  # with any other axis 0.0 — so similarity is exactly controllable.
  defp axis(i), do: for(j <- 0..1023, do: if(j == i, do: 1.0, else: 0.0))

  defp craft(axis_index, title, text, attrs \\ %{}) do
    defaults = %{
      source_title: title,
      source_ref: "ref:" <> title,
      chunk_index: 0,
      char_start: 0,
      char_end: String.length(text),
      chunk_text: text,
      embedding: axis(axis_index),
      model: "bge-m3",
      embedding_version: @version
    }

    Repo.insert!(struct(CraftKnowledge, Map.merge(defaults, attrs)))
  end

  test "ranks the nearest craft chunk first and returns its citation metadata" do
    craft(5, "On Writing Well", "cut the clutter so the author's voice can be heard")
    craft(900, "Elsewhere", "an unrelated craft note that should not come back")

    [top | _] = CraftRetrieval.retrieve_by_vector(axis(5), embedding_version: @version)

    assert top.chunk_text == "cut the clutter so the author's voice can be heard"
    assert top.source_title == "On Writing Well"
    assert top.source_ref == "ref:On Writing Well"
    assert top.chunk_index == 0
    assert top.char_start == 0
    assert_in_delta top.score, 1.0, 1.0e-6
  end

  test "drops a craft chunk below the on-subject floor" do
    craft(5, "On Subject", "a principle near the query")
    craft(900, "Off Subject", "a principle orthogonal to the query")

    titles =
      axis(5)
      |> CraftRetrieval.retrieve_by_vector(embedding_version: @version, k: 5)
      |> Enum.map(& &1.source_title)

    assert "On Subject" in titles
    refute "Off Subject" in titles
  end

  # ⛔ ANTI-VACUITY for the floor: with the floor lowered, the orthogonal chunk
  # DOES come back — so the exclusion above is the floor doing its job, not an
  # empty store or a wrong query vector.
  test "with the floor lowered, the off-subject chunk is retrieved" do
    craft(5, "On Subject", "a principle near the query")
    craft(900, "Off Subject", "a principle orthogonal to the query")

    titles =
      axis(5)
      |> CraftRetrieval.retrieve_by_vector(embedding_version: @version, k: 5, floor: -1.0)
      |> Enum.map(& &1.source_title)

    assert "Off Subject" in titles
  end

  test "the exact-version filter ignores other-version vectors" do
    craft(5, "version one", "the v1 principle", %{embedding_version: 1})
    craft(5, "version two", "the v2 principle", %{embedding_version: 2})

    titles =
      axis(5)
      |> CraftRetrieval.retrieve_by_vector(embedding_version: 1)
      |> Enum.map(& &1.source_title)

    assert "version one" in titles
    refute "version two" in titles
  end

  test "retrieve/2 embeds the query on the shared /embed path, then runs kNN" do
    # The mock /embed returns an all-0.5 vector, so a craft row stored with that
    # vector is the nearest neighbour — proving retrieve/2 embeds and then scores.
    craft(0, "Matches Mock Embed", "grounded craft principle", %{
      embedding: List.duplicate(0.5, 1024)
    })

    [top | _] = CraftRetrieval.retrieve("how do I tighten this paragraph?")
    assert top.source_title == "Matches Mock Embed"
  end
end
