defmodule Stacks.WritingAssistant.InterlocutorEval do
  @moduledoc """
      Scores the §4c public-query planner: does it target the DISCOURSE a draft
      participates in — the works it names AND the thinkers/concepts it echoes?

      Two numbers per case, deliberately separate because they pull in opposite directions:

        * RECALL — of the interlocutors a good coach should surface, how many did the planner
          target? Scored by term-match against the golden `expected` terms — deterministic,
          no judge. "Did it find Scott and Zuboff?"

        * PRECISION — of the queries the planner produced, how many target a thinker the draft
          GENUINELY engages, vs an unwarranted reach (Heidegger on a data essay)? Scored by an
          injected judge, one verdict per query. "Did it reach?"

      Reach for everything and recall is perfect while precision collapses, so neither alone
      is the score. A tuning pass is an improvement only if it HOLDS recall while lifting
      precision. This module is pure (the judge is injected); the Mix task wires the real
      planner + LLM judge.
  """

  @type expected :: %{name: String.t(), terms: [String.t()]}

  @type case_result :: %{
          id: String.t(),
          queries: [String.t()],
          recall: {non_neg_integer(), non_neg_integer()},
          matched: [String.t()],
          missed: [String.t()],
          precision: {non_neg_integer(), non_neg_integer()},
          reaches: [String.t()]
        }

  @doc """
      Score one case. `queries` is the planner's output for the case's draft; `judge_fn`
      takes `(draft, query)` and returns `true` when the draft genuinely engages that query's
      target (false = an unwarranted reach).
  """
  @spec score_case(map(), [String.t()], (String.t(), String.t() -> boolean())) :: case_result()
  def score_case(case_, queries, judge_fn) when is_list(queries) do
    expected = Map.get(case_, :expected, [])
    q_lower = Enum.map(queries, &String.downcase/1)

    matched = Enum.filter(expected, &interlocutor_hit?(&1, q_lower))
    missed = expected -- matched

    reaches =
      queries
      |> Enum.reject(fn q -> judge_fn.(Map.fetch!(case_, :draft), q) end)

    %{
      id: Map.get(case_, :id, "?"),
      queries: queries,
      recall: {length(matched), length(expected)},
      matched: Enum.map(matched, & &1.name),
      missed: Enum.map(missed, & &1.name),
      precision: {length(queries) - length(reaches), length(queries)},
      reaches: reaches
    }
  end

  @doc """
      GROUNDING recall: of the expected interlocutors, how many SURVIVE the filter into the
      grounding (`public_sources`)? QUERY recall says the planner ASKED for an interlocutor;
      grounding recall says the filter KEPT it — the number that actually reaches the answer.
      The live drive showed these diverge (query 2/2, grounding 0/2 before the semantic filter),
      which is the whole point of measuring both. Matched case-insensitively against each
      source's title, url, and snippet.
  """
  @spec grounding_recall([expected()], [map()]) :: {non_neg_integer(), non_neg_integer()}
  def grounding_recall(expected, public_sources) do
    haystack =
      Enum.map(public_sources, fn s ->
        String.downcase(
          "#{Map.get(s, :title, "")} #{Map.get(s, :url, "")} #{Map.get(s, :snippet, "")}"
        )
      end)

    matched =
      Enum.filter(expected, fn e ->
        Enum.any?(e.terms, fn term ->
          t = String.downcase(term)
          Enum.any?(haystack, &String.contains?(&1, t))
        end)
      end)

    {length(matched), length(expected)}
  end

  @doc """
      GROUNDING precision: of the sources that survived the filter into the grounding, how many
      are an expected interlocutor vs an over-reach the filter let through? The counterweight to
      grounding recall — a tuning pass improves precision only if it HOLDS recall.
  """
  @spec grounding_precision([expected()], [map()]) :: {non_neg_integer(), non_neg_integer()}
  def grounding_precision(expected, public_sources) do
    {Enum.count(public_sources, &source_on_subject?(&1, expected)), length(public_sources)}
  end

  defp source_on_subject?(source, expected) do
    hay =
      String.downcase(
        "#{Map.get(source, :title, "")} #{Map.get(source, :url, "")} #{Map.get(source, :snippet, "")}"
      )

    expected
    |> Enum.flat_map(& &1.terms)
    |> Enum.any?(fn term -> String.contains?(hay, String.downcase(term)) end)
  end

  @doc "Sum recall, precision, and grounding-recall across case results into `{n, total}` ratios."
  @spec totals([map()]) :: %{
          recall: {non_neg_integer(), non_neg_integer()},
          precision: {non_neg_integer(), non_neg_integer()},
          grounding_recall: {non_neg_integer(), non_neg_integer()}
        }
  def totals(results) do
    sum = fn key ->
      Enum.reduce(results, {0, 0}, fn r, acc -> add(Map.get(r, key, {0, 0}), acc) end)
    end

    %{
      recall: sum.(:recall),
      precision: sum.(:precision),
      grounding_recall: sum.(:grounding_recall)
    }
  end

  defp add({a, b}, {c, d}), do: {a + c, b + d}

  # An interlocutor is "hit" when ANY of its golden terms appears (case-insensitively) in ANY
  # planned query.
  defp interlocutor_hit?(%{terms: terms}, q_lower) do
    Enum.any?(terms, fn term ->
      t = String.downcase(term)
      Enum.any?(q_lower, &String.contains?(&1, t))
    end)
  end
end
