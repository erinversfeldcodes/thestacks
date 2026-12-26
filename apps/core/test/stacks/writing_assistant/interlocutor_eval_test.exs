defmodule Stacks.WritingAssistant.InterlocutorEvalTest do
  use ExUnit.Case, async: true

  alias Stacks.WritingAssistant.InterlocutorEval

  @case %{
    id: "t1",
    draft: "a draft about making people legible to power and data surveillance",
    expected: [
      %{name: "Scott", terms: ["scott", "legibility"]},
      %{name: "Zuboff", terms: ["zuboff", "surveillance capitalism"]}
    ]
  }

  defp pass_all(_draft, _query), do: true

  test "recall counts an expected interlocutor whose term appears in ANY query, case-insensitively" do
    queries = ["James C SCOTT legibility", "Zuboff surveillance capitalism", "Heidegger being"]
    r = InterlocutorEval.score_case(@case, queries, &pass_all/2)

    assert r.recall == {2, 2}
    assert r.missed == []
  end

  test "a missed interlocutor is reported, not silently dropped" do
    r = InterlocutorEval.score_case(@case, ["James C Scott legibility"], &pass_all/2)

    assert r.recall == {1, 2}
    assert "Zuboff" in r.missed
  end

  test "precision counts the judge's PASSes; the FAILs are the reaches" do
    queries = ["James C Scott legibility", "Heidegger being-in-the-world"]
    judge = fn _draft, q -> not String.contains?(String.downcase(q), "heidegger") end

    r = InterlocutorEval.score_case(@case, queries, judge)

    assert r.precision == {1, 2}
    assert r.reaches == ["Heidegger being-in-the-world"]
  end

  test "totals sum recall, precision, and grounding recall across cases" do
    r1 = %{recall: {2, 2}, precision: {3, 4}, grounding_recall: {1, 2}}
    r2 = %{recall: {1, 3}, precision: {2, 2}, grounding_recall: {2, 3}}

    assert InterlocutorEval.totals([r1, r2]) ==
             %{recall: {3, 5}, precision: {5, 6}, grounding_recall: {3, 5}}
  end

  test "grounding recall counts expected interlocutors that survive into public_sources" do
    expected = [
      %{name: "Zuboff", terms: ["zuboff", "surveillance capitalism"]},
      %{name: "Scott", terms: ["scott", "legibility", "seeing like a state"]}
    ]

    public_sources = [
      %{
        title: "Surveillance capitalism - Wikipedia",
        url: "https://en.wikipedia.org/wiki/Surveillance_capitalism",
        snippet: "Zuboff coined the term."
      }
    ]

    # Zuboff matches the title; Scott is nowhere in the sources → 1 of 2 survives.
    assert InterlocutorEval.grounding_recall(expected, public_sources) == {1, 2}
  end

  test "grounding recall is 0 when no source names an expected interlocutor" do
    expected = [%{name: "Scott", terms: ["scott", "legibility"]}]

    public_sources = [
      %{title: "Debt - Wikipedia", url: "https://en.wikipedia.org/wiki/Debt", snippet: ""}
    ]

    assert InterlocutorEval.grounding_recall(expected, public_sources) == {0, 1}
  end
end
