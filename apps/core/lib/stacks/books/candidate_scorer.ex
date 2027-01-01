defmodule Stacks.Books.CandidateScorer do
  @moduledoc """
      Pure scoring of OL/GB title-search candidates against the original
      VLM-extracted signals (title, author, raw_text), so the resolver picks the
      BEST candidate instead of the upstream's first-ranked doc (which for hard
      images is often the wrong book while the right one sits later in the same
      response).

      Weighted components: title token overlap 3.0 (overlap coefficient, not
      Jaccard — the VLM title is often longer than the catalogue's), subtitle
      evidence 2.0 (GB-only in practice; OL search docs return `subtitle: nil`),
      subject hits, raw-text corroboration, author match, exact-title bonus, and
      a derivative penalty (summaries/workbooks/study guides score against the
      original). Pure functions — no HTTP, no Repo — so `mix eval.resolver` can
      tune weights offline.
  """

  @default_weights %{
    title_overlap: 3.0,
    subtitle: 2.0,
    subject_hit: 1.0,
    raw_text: 1.5,
    author: 1.0,
    exact_title: 0.5,
    derivative_penalty: 2.0
  }

  @subject_hit_cap 3

  @default_floor 2.5

  @derivative_tokens ~w(study guide summary analysis workbook sparknotes)

  @stopwords ~w(the a an of to and in on for)

  @doc """
      Scores one candidate's OL/GB metadata (`:title`, `:subtitle`, `:author`,
      `:subjects`) against the VLM signals (`%{title, author, raw_text}`);
      nil-safe; higher is better. No threshold here — `pick_best/3` applies the
      plausibility floor. `:weights` overrides component weights (used by
      `mix eval.resolver` for offline tuning).
  """
  @spec score(candidate_meta :: map(), signals :: map(), opts :: keyword()) :: float()
  def score(candidate_meta, signals, opts \\ []) do
    w = weights(opts)
    signal_title_tokens = tokens(signals[:title])
    title_tokens = tokens(candidate_meta[:title])
    subtitle_tokens = tokens(candidate_meta[:subtitle])
    candidate_tokens = MapSet.union(title_tokens, subtitle_tokens)
    subjects_text = subjects_text(candidate_meta[:subjects])
    candidate_text = candidate_text(candidate_meta, subjects_text)

    # ⛔ TITLE overlap scores the TITLE FIELD ONLY. It used to score the
    # title∪subtitle union, which DOUBLE-COUNTED a subtitle mention alongside
    # subtitle_score — and marketing subtitles quote other books: measured,
    # "Either/Or — From the bestselling author of THE IDIOT" (6.5) outscored
    # "The Idiot" itself (5.0) for the read "The Idiot", and "Pacific Air —
    # How Fearless Flyboys…" (6.5) outscored "Flyboys" (5.0), the two live CI
    # failures. A real title split into the subtitle field still scores via
    # subtitle_score, and the union still feeds derivative_penalty (a "study
    # guide" subtitle must keep penalising).
    title_overlap_score(signal_title_tokens, title_tokens, w.title_overlap) +
      subtitle_score(signal_title_tokens, subtitle_tokens, w.subtitle) +
      subject_score(signal_title_tokens, subjects_text, w.subject_hit) +
      raw_text_score(signals[:raw_text], candidate_text, w.raw_text) +
      author_score(signals[:author], candidate_meta[:author], w.author) +
      exact_title_score(signals[:title], candidate_meta[:title], w.exact_title) +
      derivative_penalty(signal_title_tokens, candidate_tokens, w.derivative_penalty)
  end

  @doc """
      Picks the highest-scoring `{isbn, meta}` candidate and applies the
      plausibility floor. The SINGLE seam shared by the production resolver and
      `mix eval.resolver` — both must exercise identical pick logic. Sort is
      stable, so a score tie preserves the provider's own ranking (old
      first-doc-wins behaviour). Returns `:empty`, `{:ok, best, runner_up}`
      (plausible: `score >= floor`, or a corroboration waives it — author
      surname agreement, or, for a raw-text-only read, full title agreement),
      or `{:floored, best, runner_up}` (treat as no match). Options: `:floor`
      (default `#{@default_floor}`), `:weights`.
  """
  @spec pick_best([{String.t(), map()}], map(), keyword()) ::
          :empty
          | {:ok, {float(), String.t(), map()}, {float(), String.t(), map()} | nil}
          | {:floored, {float(), String.t(), map()}, {float(), String.t(), map()} | nil}
  def pick_best(candidates, signals, opts \\ [])

  def pick_best([], _signals, _opts), do: :empty

  def pick_best(candidates, signals, opts) do
    floor = Keyword.get(opts, :floor, @default_floor)

    # ⚖️ The affinity TIE-BREAK. Token overlap is blind to single-token
    # edition variants: against the read "The Idiot", both "Idioten" (the
    # same work, Norwegian edition) and "Either/Or" (a DIFFERENT work by the
    # same author) overlap zero, score identically on the author component,
    # and the stable sort hands the win to whichever the catalogue listed
    # first — measured flipping between machines, and the wrong one rides
    # the author waiver past the floor. Shared-STEM affinity breaks exactly
    # that tie ("idiot"/"idioten" share a 5-char stem; "either" shares none)
    # and can never change WHO passes the floor — only who wins among
    # score-equals — which is why `mix eval.resolver` holds.
    # ⛔ NOT Jaro: measured, jaro("the idiot","either or") = 0.64 beats
    # jaro("the idiot","idioten") = 0.34 — whole-string letter soup ranks the
    # WRONG work higher. Stems, not letters.
    [{best_score, _isbn, best_meta} = best | rest] =
      candidates
      |> Enum.map(fn {isbn, meta} -> {score(meta, signals, opts), isbn, meta} end)
      |> Enum.sort_by(
        fn {score, _isbn, meta} -> {score, title_affinity(meta, signals)} end,
        :desc
      )

    runner_up = List.first(rest)

    if best_score >= floor or author_waiver?(best_meta, signals) or
         title_read_in_full?(best_meta, signals) do
      {:ok, best, runner_up}
    else
      {:floored, best, runner_up}
    end
  end

  # ⚖️ An author match may waive a LOW title score — never a ZERO one when a
  # title was read. The waiver exists for noisy reads ("Eras History" for
  # "Erasing History": shared stems keep affinity above zero). But a read
  # title with NO stem affinity to the candidate ("The Idiot" vs "Either/Or")
  # is a coin flip on work identity that an author match cannot call — the
  # same author wrote both. Worse, the search ladder HALTS on the first
  # accepted hit, so a zero-affinity waiver from an early noisy query variant
  # PREEMPTED the cleaner variants that return the right work (measured: the
  # runner resolved "Either/Or" for "The Idiot" while the plain
  # title+surname query, never reached, returns Batuman's Idiot directly).
  # Denied, the variant reads :not_found and the ladder continues. A nil
  # title signal keeps the unconditional waiver: with nothing read there is
  # no affinity to demand, and the bag-of-words path has its own stricter
  # waiver (title_read_in_full?).
  defp author_waiver?(best_meta, signals) do
    author_match?(best_meta, signals) and
      (blank_signal?(signals[:title]) or title_affinity(best_meta, signals) > 0.0)
  end

  defp blank_signal?(nil), do: true
  defp blank_signal?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank_signal?(_), do: false

  # ⬛ THE BAG-OF-WORDS ACCEPTANCE. A raw-text-only read (no title line was
  # picked out) can never reach the floor arithmetically: with nil title and
  # nil author, `raw_text` is the only scoring component and its weight tops
  # out below the floor — so without this waiver the bag-of-words path exists
  # and is structurally dead. The waiver is "title agreement" in the cascade
  # ruling's gate vocabulary, and deliberately the STRICT direction: every
  # significant token of the candidate's OWN title must have been read off
  # the cover (subset, not overlap), with at least two such tokens so a
  # one-word title cannot ride in on a single shared word. It never fires
  # when the signals carry a title — titled candidates answer to the floor
  # and the author waiver exactly as before, which is why `mix eval.resolver`
  # is unchanged on the recorded (always-titled) corpus.
  defp title_read_in_full?(meta, signals) do
    signals[:title] in [nil, ""] and
      (
        title_tokens = tokens(meta[:title])
        read_tokens = MapSet.new(raw_text_tokens(signals[:raw_text]))

        MapSet.size(title_tokens) >= 2 and MapSet.subset?(title_tokens, read_tokens)
      )
  end

  @doc "The default plausibility floor used by `pick_best/3`."
  @spec default_floor() :: float()
  def default_floor, do: @default_floor

  @doc "The default component weights used by `score/3`."
  @spec default_weights() :: %{atom() => float()}
  def default_weights, do: @default_weights

  @doc """
      True when the candidate has author corroboration — the same
      positive-evidence-only surname check that feeds the author component
      of `score/2` (a match contributes, a mismatch never penalises).

      Exposed so the resolver's plausibility floor can waive itself for
      author-corroborated candidates: a scored author match at any total
      score is strong evidence the pick is not a garbage fuzzy match.
  """
  @spec author_match?(candidate_meta :: map(), signals :: map()) :: boolean()
  def author_match?(candidate_meta, signals) do
    surname_match?(signals[:author], candidate_meta[:author])
  end

  defp weights(opts) do
    Map.merge(@default_weights, Map.new(Keyword.get(opts, :weights, [])))
  end

  defp title_overlap_score(signal_tokens, candidate_tokens, weight) do
    min_size = min(MapSet.size(signal_tokens), MapSet.size(candidate_tokens))

    if min_size == 0 do
      0.0
    else
      hits = MapSet.size(MapSet.intersection(signal_tokens, candidate_tokens))
      weight * hits / min_size
    end
  end

  defp subtitle_score(signal_tokens, subtitle_tokens, weight) do
    if MapSet.size(signal_tokens) == 0 or MapSet.size(subtitle_tokens) == 0 do
      0.0
    else
      hits = MapSet.size(MapSet.intersection(signal_tokens, subtitle_tokens))
      weight * hits / MapSet.size(signal_tokens)
    end
  end

  defp subject_score(signal_tokens, subjects_text, weight) do
    if subjects_text == "" do
      0.0
    else
      hits = Enum.count(signal_tokens, &String.contains?(subjects_text, &1))
      weight * min(hits, @subject_hit_cap)
    end
  end

  defp raw_text_score(raw_text, candidate_text, weight) do
    raw_tokens = raw_text_tokens(raw_text)

    if raw_tokens == [] or candidate_text == "" do
      0.0
    else
      hits = Enum.count(raw_tokens, &String.contains?(candidate_text, &1))
      weight * hits / length(raw_tokens)
    end
  end

  defp author_score(signal_author, candidate_author, weight) do
    if surname_match?(signal_author, candidate_author), do: weight, else: 0.0
  end

  defp surname_match?(signal_author, candidate_author) do
    surname = signal_author |> normalize() |> String.split() |> List.last()
    surname != nil and MapSet.member?(tokens(candidate_author), surname)
  end

  defp exact_title_score(signal_title, candidate_title, weight) do
    normalised = normalize(signal_title)

    if normalised != "" and normalised == normalize(candidate_title) do
      weight
    else
      0.0
    end
  end

  # ⚠️ Scans title AND subtitle tokens, because the subtitle is where a
  # commentary hides: "Luminous Emptiness: a GUIDE TO the Tibetan Book of the
  # Dead" outranked the actual Tibetan Book of the Dead on a clear-cover
  # photograph (cascade run 4, 2026-11-20) — its subtitle earned the full
  # overlap score while the penalty, scanning only the two-word title, never
  # fired. A derivative that names its subject in the subtitle is the COMMON
  # derivative shape, not the edge case.
  defp derivative_penalty(signal_title_tokens, candidate_title_tokens, weight) do
    candidate_derivative? =
      Enum.any?(@derivative_tokens, &MapSet.member?(candidate_title_tokens, &1))

    signal_derivative? = Enum.any?(@derivative_tokens, &MapSet.member?(signal_title_tokens, &1))

    if candidate_derivative? and not signal_derivative?, do: -weight, else: 0.0
  end

  # Title affinity for the sort tie-break above: per signal-title token, the
  # best shared-prefix ratio against the candidate's tokens, averaged. Zero
  # when either side carries no title, so untitled reads keep their ordering.
  defp title_affinity(meta, signals) do
    sig = tokens(signals[:title] || "")
    cand = tokens(meta[:title] || "")

    if MapSet.size(sig) == 0 or MapSet.size(cand) == 0 do
      0.0
    else
      sig
      |> Enum.map(fn s -> cand |> Enum.map(&stem_affinity(s, &1)) |> Enum.max() end)
      |> then(&(Enum.sum(&1) / length(&1)))
    end
  end

  # Shared-prefix ratio: "idiot"/"idioten" → 5/7. A prefix shorter than four
  # characters says nothing about shared stems, so short tokens count only on
  # exact equality.
  defp stem_affinity(a, a), do: 1.0

  defp stem_affinity(a, b) do
    prefix = common_prefix_len(a, b)
    if prefix >= 4, do: prefix / max(String.length(a), String.length(b)), else: 0.0
  end

  defp common_prefix_len(a, b), do: do_prefix(String.graphemes(a), String.graphemes(b), 0)

  defp do_prefix([h | ta], [h | tb], n), do: do_prefix(ta, tb, n + 1)
  defp do_prefix(_, _, n), do: n

  defp normalize(nil), do: ""

  defp normalize(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(~r/['’]/u, "")
    |> String.replace(~r/[^[:alnum:]\s]/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp tokens(text) do
    text
    |> normalize()
    |> String.split()
    |> Enum.reject(&(&1 in @stopwords or String.length(&1) < 2))
    |> MapSet.new()
  end

  defp candidate_text(candidate_meta, subjects_text) do
    [normalize(candidate_meta[:title]), normalize(candidate_meta[:subtitle]), subjects_text]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp subjects_text(subjects) when is_list(subjects) do
    subjects
    |> Enum.filter(&is_binary/1)
    |> Enum.map_join(" ", &normalize/1)
    |> String.trim()
  end

  defp subjects_text(_), do: ""

  defp raw_text_tokens(nil), do: []

  defp raw_text_tokens(text) when is_binary(text) do
    text
    |> normalize()
    |> collapse_fragments()
    |> String.split()
    |> Enum.reject(&(&1 in @stopwords or String.length(&1) < 3))
    |> Enum.uniq()
  end

  defp collapse_fragments(text) do
    Regex.replace(~r/\b(\w)\s+(?=\w)/u, text, "\\1")
  end
end
