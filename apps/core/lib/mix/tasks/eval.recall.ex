defmodule Mix.Tasks.Eval.Recall do
  @shortdoc "Measures candidate-generation RECALL of the title-search resolver"

  @moduledoc """
      Does `Stacks.Books.ISBNResolver` GENERATE the correct book among candidates?
      Recall is the upper bound on resolution: the scorer (`mix eval.resolver`) can
      only ever pick an ISBN that candidate generation already returned, so a miss
      here caps everything downstream. `eval.resolver` tests the pick; this tests
      the generation it picks from — the seam that had no offline eval.

          mix eval.recall --record   # LIVE: hit OL/GB, snapshot each case's candidate set
          mix eval.recall            # OFFLINE: replay the snapshot, score recall, gate

      `--record` runs the real OL/GB lookups (no GPU/Modal — just HTTP) for every
      `priv/eval/recall_corpus.exs` case: it resolves each case's `:truth` book to
      its ISBN set and captures the ISBNs generated from the actual `:signals`
      read, writing both to `priv/eval/recall_fixtures.exs`. The default offline
      run replays that snapshot, scores recall per case (a truth ISBN appears in
      the recalled set), prints a win-rate, and exits 1 on a regression against the
      corpus's pinned `:known_failure` flags — the same gate shape as
      `mix eval.resolver`. Re-record when the OL/GB catalogue or the query variants
      change.
  """

  use Mix.Task

  alias Stacks.Books.ISBNResolver

  @switches [record: :boolean, corpus: :string, fixtures: :string]

  @impl Mix.Task
  def run(argv) do
    {cli, _, invalid} = OptionParser.parse(argv, strict: @switches)

    if invalid != [] do
      Mix.raise("eval.recall: invalid option(s): #{inspect(invalid)}")
    end

    if cli[:record], do: record(cli), else: evaluate(cli)
  end

  # ── record: live OL/GB, snapshot the candidate sets ──
  defp record(cli) do
    Mix.Task.run("app.start")
    # Force the REAL HTTP client even under MIX_ENV=test (where the mock roster is
    # the default), the same swap `mix eval.cascade` makes for its live tier.
    Application.put_env(:core, :isbn_http_client, Stacks.Books.HttpClient)
    # Google Books is keyless-rate-limited to near-nothing (429s) without this;
    # the key lives in the environment (.env), not in test config.
    Application.put_env(:core, :google_books_api_key, System.get_env("GOOGLE_BOOKS_API_KEY"))

    corpus = load_corpus(cli)
    Mix.shell().info("eval.recall --record — #{length(corpus)} cases, LIVE OL/GB\n")

    fixtures =
      Enum.map(corpus, fn entry ->
        truth = entry.truth
        truth_isbns = ISBNResolver.candidate_isbns(truth.title, truth.author, nil, pause_ms: 500)
        s = entry.signals

        recalled =
          ISBNResolver.candidate_isbns(s[:title], s[:author], s[:raw_text], pause_ms: 500)

        Mix.shell().info(
          "#{String.pad_trailing(entry.id, 34)} truth=#{length(truth_isbns)} recalled=#{length(recalled)}" <>
            if(truth_isbns == [], do: "  ⚠ TRUTH DID NOT RESOLVE", else: "")
        )

        %{id: entry.id, truth_isbns: truth_isbns, recalled_isbns: recalled}
      end)

    path = fixtures_path(cli)
    File.write!(path, inspect(fixtures, limit: :infinity, pretty: true) <> "\n")

    Mix.shell().info("\nwrote #{length(fixtures)} fixtures to #{path}")

    Mix.shell().info(
      "Review truth_isbns (a 0 means the clean truth query failed — fix that case), " <>
        "then run `mix eval.recall` to score and pin real known_failures."
    )
  end

  # ── evaluate: offline replay, score, gate ──
  defp evaluate(cli) do
    _ = Application.load(:core)
    corpus = load_corpus(cli)
    fixtures = load_fixtures(cli)
    by_id = Map.new(fixtures, &{&1.id, &1})

    Mix.shell().info("eval.recall — offline replay of #{length(corpus)} cases\n")

    results =
      Enum.map(corpus, fn entry ->
        outcome = classify(Map.get(by_id, entry.id), Map.get(entry, :known_failure, false))
        print_entry(entry, Map.get(by_id, entry.id), outcome)
        outcome
      end)

    summarise(results)
  end

  defp classify(nil, _known_failure), do: :missing_fixture
  defp classify(%{truth_isbns: []}, _known_failure), do: :no_truth

  defp classify(%{truth_isbns: truth, recalled_isbns: recalled}, known_failure) do
    recalled? = not MapSet.disjoint?(MapSet.new(truth), MapSet.new(recalled))

    case {recalled?, known_failure} do
      {true, false} -> :pass
      {true, true} -> :xpass
      {false, false} -> :fail
      {false, true} -> :xfail
    end
  end

  defp print_entry(entry, fixture, outcome) do
    detail =
      case fixture do
        %{truth_isbns: t, recalled_isbns: r} -> "truth=#{length(t)} recalled=#{length(r)}"
        _ -> "no fixture"
      end

    Mix.shell().info("#{label(outcome)} #{String.pad_trailing(entry.id, 34)} #{detail}")
  end

  defp label(:pass), do: "PASS "
  defp label(:fail), do: "FAIL "
  defp label(:xfail), do: "XFAIL"
  defp label(:xpass), do: "XPASS"
  defp label(:no_truth), do: "NOTRU"
  defp label(:missing_fixture), do: "NOFIX"

  defp summarise(results) do
    counts = Enum.frequencies(results)
    get = &Map.get(counts, &1, 0)
    scored = get.(:pass) + get.(:fail) + get.(:xfail) + get.(:xpass)
    wins = get.(:pass) + get.(:xpass)

    Mix.shell().info("")

    Mix.shell().info(
      "Summary: #{get.(:pass)} pass, #{get.(:fail)} fail, #{get.(:xfail)} known-fail, " <>
        "#{get.(:xpass)} xpass, #{get.(:no_truth)} no-truth, #{get.(:missing_fixture)} no-fixture" <>
        if(scored > 0,
          do: " — recall #{wins}/#{scored} (#{round(wins * 100 / scored)}%)",
          else: ""
        )
    )

    if get.(:xpass) > 0 do
      Mix.shell().info(
        "NOTE: #{get.(:xpass)} known_failure case(s) now recall — clear the flag to pin the win."
      )
    end

    if get.(:no_truth) > 0 do
      Mix.shell().error(
        "WARN: #{get.(:no_truth)} case(s) have no truth ISBNs — the clean truth query failed; fix the corpus or re-record."
      )
    end

    if get.(:missing_fixture) > 0 do
      Mix.raise(
        "eval.recall: #{get.(:missing_fixture)} case(s) have no fixture — run `mix eval.recall --record` first."
      )
    end

    if get.(:fail) > 0 do
      Mix.shell().error("FAIL: #{get.(:fail)} recall regression(s) against pinned expectations.")
      exit({:shutdown, 1})
    end
  end

  defp load_corpus(cli) do
    path = Keyword.get(cli, :corpus, app_path("priv/eval/recall_corpus.exs"))
    eval_list!(path, "corpus")
  end

  defp load_fixtures(cli) do
    path = fixtures_path(cli)

    unless File.exists?(path) do
      Mix.raise("eval.recall: no fixtures at #{path} — run `mix eval.recall --record` first.")
    end

    eval_list!(path, "fixtures")
  end

  defp fixtures_path(cli) do
    Keyword.get(cli, :fixtures, app_path("priv/eval/recall_fixtures.exs"))
  end

  defp eval_list!(path, what) do
    unless File.exists?(path) do
      Mix.raise("eval.recall: #{what} not found at #{path}")
    end

    {list, _bindings} = Code.eval_file(path)

    unless is_list(list) and list != [] do
      Mix.raise("eval.recall: #{what} at #{path} must evaluate to a non-empty list")
    end

    list
  end

  defp app_path(rel) do
    case Application.app_dir(:core) do
      dir when is_binary(dir) -> Path.join(dir, rel)
      _ -> Path.join([File.cwd!(), "apps/core", rel])
    end
  end
end
