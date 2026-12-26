defmodule Mix.Tasks.Eval.Vision do
  @shortdoc "Scores the vision service against the labelled corpus, gating on no regression"

  @moduledoc """
      Runs every image in `priv/eval/vision_corpus.exs` through the REAL vision
      seam (`Stacks.AI.Client.call_vision/2`, the same call the upload path makes)
      and scores the answers against their labels.

          mix eval.vision                  # score, compare to the baseline, gate
          mix eval.vision --record         # write today's score as the new baseline
          mix eval.vision --corpus path    # an alternative corpus
          mix eval.vision --against-reference  # gate against the 7B end-state reference

      ## Why this gates on no-regression rather than a threshold

      One image changing its mind moves a small stratum by whole points, so an
      "≥90%" gate would fire on noise, and the first time it went red for a
      benign reason someone would raise the threshold rather than investigate —
      which is how a gate becomes decoration. Instead the score is compared
      per-stratum against `priv/eval/vision_baseline.json` and the task fails
      only when a stratum gets WORSE. (The corpus grew from the original six
      fixtures to the 122-image stratified corpus this rationale was written
      to await.)

      ## The two baselines, and which one `--record` writes

      `--record` overwrites `vision_baseline.json` — the model-stamped,
      DROP-IN gate for whatever model is deployed. It is NOT the end-state
      bar. That bar is `priv/eval/vision_baseline_7b_reference.json`: the
      Qwen2.5-VL-7B reference (86/122, per-stratum), preserved read-only by
      convention, which the FULL CASCADE must meet with no stratum below its
      7B score. The ruled T4+4B swap concedes `illegible`, `hostile_barcode`
      and `book_adjacent` only until the CPU-first tiers and the spine review
      land; if the cascade cannot clear the reference then, the recorded
      fallback is L4 + the 7B. Wiring the reference comparison into one
      consolidated gate is the build wave's gate child; until that lands,
      re-recording after a model swap is how the accepted regression would
      silently become the permanent bar — so never `--record` without also
      checking this section's reference file survives untouched.

      ## Why it can skip, and why the skip is loud

      Scoring needs a real GPU behind the vision endpoint. With no endpoint
      configured the task SKIPS — but says so on stdout and exits 0 only because
      "not run" is not "regressed". A caller that needs the gate enforced sets
      `EVAL_VISION_REQUIRED=1`, which turns the skip into a failure. That switch
      exists because a gate that quietly no-ops when its dependency is missing is
      the exact shape of a gate everyone believes in and nobody runs.
  """

  use Mix.Task

  alias Stacks.AI.Client

  @switches [record: :boolean, corpus: :string, stratum: :string, against_reference: :boolean]
  @baseline_path "priv/eval/vision_baseline.json"
  @reference_basename "vision_baseline_7b_reference.json"
  @reference_path "priv/eval/#{@reference_basename}"
  @call_attempts 3
  @retry_pause_ms 30_000

  @impl Mix.Task
  def run(argv) do
    Mix.Task.run("app.start")
    {cli, _, _} = OptionParser.parse(argv, strict: @switches)

    corpus =
      cli
      |> Keyword.get(:corpus)
      |> load_corpus()
      |> only_stratum(Keyword.get(cli, :stratum))

    point_client_at_configured_service()

    if skip?() do
      skip_or_fail()
    else
      record? = Keyword.get(cli, :record, false)
      against_reference? = Keyword.get(cli, :against_reference, false)

      if record? and against_reference? do
        Mix.raise(
          "eval.vision: --record with --against-reference would overwrite the 7B " <>
            "end-state reference — the exact failure the two-baseline protocol exists " <>
            "to prevent. The reference is read-only; record only the drop-in baseline."
        )
      end

      results = score_corpus(corpus)
      report(results)
      gate(results, record?, against_reference?)
    end
  end

  @doc false
  # ⛔ A STRATUM FILTER, AND IT REFUSES AN EMPTY SELECTION. `--stratum
  # clean_barcode` runs only the tier that needs no GPU, which is what makes an
  # every-PR run conceivable at all — the VLM tiers need a deployed service.
  #
  # ⚠️ A misspelled stratum selects nothing, and a run over nothing would score
  # 0/0 and report no regression — a gate passing because it tested nothing,
  # which is the shape this whole issue exists to remove. So an empty selection
  # raises rather than scoring.
  def only_stratum(corpus, nil), do: corpus

  def only_stratum(corpus, name) do
    wanted = String.to_atom(name)

    case Enum.filter(corpus, &(&1.stratum == wanted)) do
      [] ->
        Mix.raise(
          "eval.vision: no corpus item has stratum #{inspect(wanted)}. " <>
            "Known strata: #{corpus |> Enum.map(& &1.stratum) |> Enum.uniq() |> inspect()}. " <>
            "A run over an empty selection would score 0/0 and report no regression."
        )

      filtered ->
        filtered
    end
  end

  # `config/runtime.exs` only reads VISION_SERVICE_URL when PHX_SERVER is set, so
  # outside a running server the compile-time default (`http://localhost:8000`)
  # wins and every call dies on econnrefused against a service that was never
  # there. Setting the env var is how you say "score THIS deployment", and this
  # is the task that acts on it — otherwise the variable silently means nothing
  # and the failures look like the model rather than the wiring.
  # ⚖️ SERIAL BY DEFAULT, CONCURRENT BY EXPLICIT CHOICE. The sidecar was built
  # for concurrency (`max_containers=10`; production drives it 20-wide), yet
  # this harness ran 122 cases one at a time — which is most of a deploy's
  # wall-clock and the expensive shape for a per-lifetime-billed container: a
  # concurrent batch amortises one idle tail where serial calls each pay their
  # own. `EVAL_VISION_CONCURRENCY` opts a caller in; the default stays 1
  # because defaults are the baseline every recorded run was measured on.
  #
  # ⚠️ CONCURRENCY CHANGES WHAT THE LATENCY COLUMNS MEAN. Calls queueing
  # inside a shared container inflate per-case wall times, so a concurrent
  # run's latency rows are not comparable with a serial baseline's — accuracy
  # is unaffected, which is all the GATE reads. The artefact records the
  # concurrency so nobody compares across that line unknowingly.
  def eval_concurrency do
    case Integer.parse(System.get_env("EVAL_VISION_CONCURRENCY") || "1") do
      {n, ""} when n >= 1 -> min(n, 10)
      _ -> 1
    end
  end

  defp score_corpus(corpus) do
    case eval_concurrency() do
      1 ->
        Enum.map(corpus, &score_image/1)

      n ->
        Mix.shell().info("scoring #{length(corpus)} cases #{n}-wide")

        # ⬛ `ordered: true` (the default) is load-bearing: the artefact's case
        # order is corpus order, and downstream diffing of two artefacts
        # depends on it. `timeout: :infinity` because each call already
        # carries its own HTTP timeout and retry budget — a second, racing
        # timeout here would convert one slow case into a crashed run.
        corpus
        |> Task.async_stream(&score_image/1, max_concurrency: n, timeout: :infinity)
        |> Enum.map(fn {:ok, result} -> result end)
    end
  end

  defp point_client_at_configured_service do
    case System.get_env("VISION_SERVICE_URL") do
      nil -> :ok
      "" -> :ok
      url -> Application.put_env(:core, :vision_service_url, url)
    end
  end

  defp skip?, do: is_nil(System.get_env("VISION_SERVICE_URL")) and Mix.env() != :test

  defp skip_or_fail do
    msg =
      "eval.vision: SKIPPED — VISION_SERVICE_URL is not set, so there is no vision " <>
        "service to score against. This is not a pass."

    if System.get_env("EVAL_VISION_REQUIRED") == "1" do
      Mix.raise(msg <> " EVAL_VISION_REQUIRED=1 is set, so a skip is a failure.")
    else
      Mix.shell().info(msg)
    end
  end

  @doc false
  # Public for `mix eval.cascade`: the two harnesses must read the SAME corpus
  # the same way, or their per-stratum tables stop being comparable.
  def load_corpus(nil),
    do: load_corpus(Application.app_dir(:core, "priv/eval/vision_corpus.exs"))

  def load_corpus(path) do
    path = if File.exists?(path), do: path, else: Path.join(File.cwd!(), path)
    {corpus, _} = Code.eval_file(path)
    corpus
  end

  @doc false
  # ⚠️ Public for the unreadable branch specifically, which returns BEFORE any
  # service call and so is the one outcome of the three that can be asserted
  # without a network. The other two need a live service and are covered at
  # `gate/2`, where the decision they feed actually lives.
  def score_image(%{path: path} = item) do
    full = Path.join(root(), path)

    case File.read(full) do
      # ⛔ UNSCORED, NOT A MISS. A fixture the harness cannot read is a fact
      # about the CORPUS — it was moved, renamed, or never committed — and
      # scoring it as a wrong answer makes the corpus's own decay look like the
      # model regressing. The three outcomes this task can reach are "wrong
      # answer", "could not ask" and "could not read the question", and only the
      # first is evidence about the model.
      {:error, reason} ->
        Map.merge(item, %{
          ok: false,
          unscored: true,
          detail: "unreadable fixture (#{inspect(reason)}) — the corpus, not the model"
        })

      {:ok, bytes} ->
        b64 = Base.encode64(bytes)

        # ⚖️ Wall-clock around the whole retried call, measured here rather than
        # taken from the response's own stage timings. They answer different
        # questions: the stages say where the service spent its time, the wall
        # says what a reader waited — and the gap between them is queueing and
        # transport, which a candidate that moves work off the GPU would change.
        started = System.monotonic_time(:millisecond)
        outcome = analyze_with_retry(b64, @call_attempts)
        wall_ms = System.monotonic_time(:millisecond) - started

        case outcome do
          {:error, reason} ->
            Map.merge(item, %{
              ok: false,
              unscored: true,
              detail: "call failed after #{@call_attempts} attempt(s): #{inspect(reason)}"
            })

          {classified, isbns, titles, resp} ->
            # ⚠️ A nil expectation PASSES, for both identity fields, and that is
            # a deliberate hole with a cost worth stating: 7 of the 8 original
            # fixtures carry no expected ISBN, so `isbn_ok` was unconditionally
            # true for them and the identity half of their score could not fail.
            # `expect_title` closes that for a fixture whose edition is unknown
            # but whose work is known — a photograph is of one physical copy, so
            # its ISBN is that edition's and cannot be derived from a title.
            #
            # ⛔ Matching is case- and whitespace-insensitive CONTAINMENT, not
            # equality: the service returns the title as printed on the cover
            # ("Flyboys: A True Story of Courage"), while ground truth records
            # the work ("Flyboys"). Equality would red every correct answer.
            title_ok = identity_ok?(Map.get(item, :expect_title), titles)
            multi = multi_recall(Map.get(item, :expect_titles), titles)

            Map.merge(item, %{
              ok: scored_ok?(item, classified, isbns, title_ok, multi),
              recall: multi && multi.recall,
              found: multi && multi.found,
              n_titles: multi && multi.total,
              detail:
                "is_book=#{classified} isbns=#{inspect(Enum.take(isbns, 3))}" <>
                  (multi_detail(multi) ||
                     identity_detail(Map.get(item, :expect_title), titles, title_ok)),
              tier: Map.get(resp, "tier"),
              # ⛔ Carried on the RESULT, not only the process dictionary. `score_image`
              # runs in a `Task.async_stream` worker at concurrency > 1, so the
              # `record_model_used` Process.put there is invisible to the main
              # process that builds the identity — which keyed every concurrent
              # run's baseline on "unknown". The result crosses the boundary.
              model_used: Map.get(resp, "model_used"),
              timings_ms: Map.get(resp, "timings_ms"),
              # ⚠️ Read from the dispatch LIST, because the flat `gpu_cold` key
              # this once read no longer exists — the contract became
              # `gpu_dispatches` when a reviewer found that a single flag
              # described only the classify dispatch. `Map.get` on a removed
              # key returns nil silently, so this reported "no cold start" for
              # every fixture and no test noticed.
              gpu_cold: any_cold?(Map.get(resp, "gpu_dispatches")),
              # ⛔ THE SHADOW MEASUREMENT'S ONLY ROUTE INTO THE ARTEFACT. The
              # CPU text pass runs on every request and the VLM still answers,
              # so what it read exists ONLY here — drop this key and the whole
              # experiment produces no evidence while every run still passes.
              # That is the shape of every discarded field this task has
              # already lost once: `tier`, `timings_ms`, `model_used`.
              ocr_attempt: Map.get(resp, "ocr_attempt"),
              wall_ms: wall_ms
            })
        end
    end
  end

  # Identity scoring. Absent expectation → pass (see the caller's note on what
  # that costs). Present → the expected string must appear, normalised, inside
  # one of the strings the service returned.
  @doc false
  # Public for `mix eval.cascade`: identity matching is the comparability-
  # critical rule (normalised containment) — a second implementation would
  # agree on the easy cases and drift on the ones that matter.
  # Multi-book recall: for an `:expect_titles` image (a pile / dense shelf), how
  # many of the expected titles appear among the returned ones. nil for a normal
  # single-book entry. This is the per-spine-crop metric — whole-image vs
  # detect-and-crop is judged by whether `titles=found/total` rises. `ok` is the
  # strict all-found case; the fraction in the detail is the real signal.
  defp multi_recall(nil, _returned), do: nil
  defp multi_recall([], _returned), do: nil

  defp multi_recall(expected, returned) do
    found = Enum.count(expected, &identity_ok?(&1, returned))
    %{found: found, total: length(expected), recall: found / length(expected)}
  end

  defp multi_detail(nil), do: nil
  defp multi_detail(%{found: f, total: t}), do: " titles=#{f}/#{t}"

  def identity_ok?(nil, _returned), do: true
  def identity_ok?("", _returned), do: true

  # An expected identity may carry ALTERNATES (a list): the catalogue sometimes
  # surfaces the same WORK under another edition's title ("Idioten" for Elif
  # Batuman's "The Idiot"), and a truth set must not fail the correct work over
  # the catalogue's choice of edition. Any one alternate matching is a match.
  def identity_ok?(alternates, returned) when is_list(alternates),
    do: Enum.any?(alternates, &identity_ok?(&1, returned))

  def identity_ok?(expected, returned) do
    want = normalise_identity(expected)

    Enum.any?(returned, fn got ->
      normalised = got |> unfold_catalogue_inversion() |> normalise_identity()

      # ⚖️ Two comparisons, both containment: as-normalised, and SPACELESS.
      # The catalogue writes "Selfsufficiency" where the cover hyphenates
      # "Self-Sufficiency" — normalisation turns one into "self sufficiency"
      # and the other into "selfsufficiency", and a single space fails the
      # match on the CORRECT book. Spaceless containment cannot create a new
      # false positive that spaced containment lacked: removing spaces only
      # merges the same letters in the same order.
      String.contains?(normalised, want) or
        String.contains?(despace(normalised), despace(want))
    end)
  end

  # "Year of Magical Thinking, The" is the catalogue's filing convention for
  # "The Year of Magical Thinking" — the first full cascade run failed FOUR
  # correctly-resolved clear covers on artifacts of exactly this class, which
  # is the eval scoring the catalogue's typography instead of the answer.
  defp unfold_catalogue_inversion(title) do
    case Regex.run(~r/\A(.+),\s+(The|A|An)\z/iu, String.trim(to_string(title))) do
      [_, rest, article] -> article <> " " <> rest
      _ -> to_string(title)
    end
  end

  defp despace(s), do: String.replace(s, " ", "")

  # Illegible/unreadable cases succeed by NOT guessing (abstain_ok): pass when the
  # model returned no ISBN (an honest "can't identify this") or read the correct
  # one, failing ONLY a confident WRONG ISBN — the outcome that defeats the ISBN
  # hard gate. is_book/title are not gated: both "a book I can't read" and "I can't
  # make this out" are acceptable abstentions. Every other case is scored on the
  # book + ISBN + title match.
  # Multi-book (pile/shelf): strict all-found; the fraction in the detail is the
  # real per-spine-crop signal.
  defp scored_ok?(_item, _classified, _isbns, _title_ok, %{recall: recall}), do: recall == 1.0

  defp scored_ok?(%{abstain_ok: true} = item, _classified, isbns, _title_ok, _multi),
    do: isbns == [] or item.expect_isbn in isbns

  defp scored_ok?(item, classified, isbns, title_ok, _multi) do
    book_ok = classified == item.expect_book
    isbn_ok = is_nil(item.expect_isbn) or item.expect_isbn in isbns
    book_ok and isbn_ok and title_ok
  end

  defp identity_detail(nil, _returned, _ok), do: ""
  defp identity_detail("", _returned, _ok), do: ""

  defp identity_detail(expected, returned, ok) do
    " title_expected=#{inspect(expected)} title_ok=#{ok}" <>
      " returned=#{inspect(Enum.take(returned, 2))}"
  end

  # ⚠️ Punctuation is stripped, not just case and space: a cover prints
  # "Flyboys:" and a subtitle follows, while ground truth has no colon.
  defp normalise_identity(s) do
    s
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, " ")
    |> String.trim()
  end

  # A failed CALL is not a wrong ANSWER. A freshly deployed service answers its
  # first heavy request only after loading the model, and past the HTTP window
  # the platform answers 303 instead of waiting — so the failed first call IS
  # the warmup, and a retry scores the now-warm service. Only after the
  # attempts are spent does the case become unscored — never a wrong answer,
  # because counting it as one once reported a cold cache as "model regressed".
  defp analyze_with_retry(b64, attempts) when attempts > 1 do
    case analyze(b64) do
      {:error, _reason} ->
        Process.sleep(@retry_pause_ms)
        analyze_with_retry(b64, attempts - 1)

      scored ->
        scored
    end
  end

  defp analyze_with_retry(b64, _last), do: analyze(b64)

  # The production seam exactly: `Stacks.Moderation` posts `%{image: b64}` to
  # /analyze and reads a CLASSIFICATION_RESULT_* enum plus a `books` list, each
  # entry carrying `potential_isbns`. One call answers both questions this corpus
  # asks. Scoring against a different endpoint or payload shape would measure
  # something no reader ever exercises — an earlier draft called /classify with
  # `%{image_b64: ...}` and got `malformed_request` from a perfectly healthy
  # service, which reads as a model failure and is not one.
  #
  # proto-enum-coverage: ClassificationResult ignore
  #   CLASSIFICATION_RESULT_AMBIGUOUS, CLASSIFICATION_RESULT_NOT_BOOK
  #   — this comparison answers one question, "did the model call this a book?",
  #   and for both the answer is no. AMBIGUOUS counts as "not a book" because the
  #   upload path cannot shelve an ambiguous result either, so scoring it as a
  #   hit would flatter the model against what a reader actually gets. Naming
  #   them separately would let the two agree in the enum and disagree here.
  defp analyze(b64) do
    case Client.call_vision("analyze", %{image: b64}) do
      {:ok, %{"classification" => classification} = resp} ->
        isbns =
          resp
          |> Map.get("books", [])
          |> Enum.flat_map(fn b -> Map.get(b, "potential_isbns") || [] end)

        # ⛔ `title` and `author` were on this response and discarded, which is
        # why the corpus could not score IDENTITY. `/analyze` has returned both
        # per detected book all along (vision.proto:158-161); the harness read
        # only the ISBN list, so a fixture whose edition ISBN is unknown — which
        # is most of them, because a photograph is of one physical copy — had no
        # scoreable ground truth at all and passed vacuously.
        #
        # ⚖️ A title is a weaker claim than an ISBN and is kept separate rather
        # than folded in: an ISBN match is proof of edition, a title match is
        # proof of work. Collapsing them would let a title agreement report as
        # an edition identification.
        titles =
          resp
          |> Map.get("books", [])
          |> Enum.flat_map(fn b -> [Map.get(b, "title"), Map.get(b, "author")] end)
          |> Enum.reject(&(is_nil(&1) or &1 == ""))

        # ⛔ THE MODEL NAMES ITSELF, AND THE IDENTITY USED TO IGNORE IT.
        #
        # `model_identity/0` read `:core, :vision_model` — set NOWHERE in this
        # repository, so every real run keyed its baseline on the string
        # `"unknown"` and the gate printed it: "no regression (baseline 6 for
        # unknown)". The only varying part was the service URL, and a redesign
        # deploys to the same Modal app — so a new architecture would have
        # inherited the VLM's number, which is the exact inheritance this
        # keying was added to prevent.
        #
        # ⚖️ `/analyze` has returned `model_used` all along and
        # `Stacks.Moderation` already reads it. It was on the very response this
        # function parsed and discarded. An identity the service asserts about
        # itself cannot drift from what actually answered.
        record_model_used(Map.get(resp, "model_used"))

        # ⛔ THE TIER AND THE STAGE TIMINGS WERE ON THIS RESPONSE AND DISCARDED
        # TOO, which left accuracy and speed in different systems: this task
        # scored correctness with no timing at all, while the latency histogram
        # measured production traffic with no notion of whether the answer was
        # right. So no single run could say what a candidate architecture costs
        # for the accuracy it buys — which is the only comparison that settles
        # "do we need the GPU?".
        #
        # ⚖️ Carried on the result rather than accumulated in the process
        # dictionary like `model_used`, because that one is the same answer for
        # every image in a run and these differ per fixture — which is the
        # point of reporting them.
        {classification == "CLASSIFICATION_RESULT_BOOK", isbns, titles, resp}

      other ->
        {:error, other}
    end
  end

  @doc false
  def root do
    # The fixtures sit at the umbrella root, but this task may be invoked from
    # there or from apps/core, and `Application.app_dir/1` points into _build.
    # Walk up until the images directory is actually found rather than counting
    # "../" levels against one assumed working directory.
    Enum.reduce_while(0..6, File.cwd!(), fn _, dir ->
      if File.dir?(Path.join(dir, "images")),
        do: {:halt, dir},
        else: {:cont, Path.expand("..", dir)}
    end)
  end

  # ⚖️ One column, not four. The tier and the wall clock are what a reader
  # compares between two architectures; the per-stage breakdown is for
  # diagnosing one, and printing it inline would push the detail that says
  # whether the answer was RIGHT off the edge of the terminal.
  defp timing_column(r) do
    case Map.get(r, :wall_ms) do
      # ⚖️ Padded blank rather than omitted, so an unscored row stays aligned
      # with the timed ones above it — a column that disappears for some rows
      # makes the ones that have a figure harder to compare, which is the only
      # reason the column is here.
      nil -> String.pad_trailing("", 16)
      wall -> String.pad_trailing("#{wall}ms #{short_tier(Map.get(r, :tier))}", 16)
    end
  end

  # ⚖️ nil, not false, when the response carries no dispatch list at all: a
  # service too old to report them is a different fact from one that reported
  # none, and printing "warm" for the first would be a claim we cannot make.
  defp any_cold?(dispatches) when is_list(dispatches),
    do: Enum.any?(dispatches, &match?(%{"cold" => true}, &1))

  defp any_cold?(_), do: nil

  defp short_tier(nil), do: "?"
  defp short_tier("ANALYSIS_TIER_BARCODE"), do: "barcode"
  defp short_tier("ANALYSIS_TIER_VLM_CLASSIFY"), do: "vlm-cls"
  defp short_tier("ANALYSIS_TIER_VLM_EXTRACT"), do: "vlm-ext"
  defp short_tier("ANALYSIS_TIER_OCR"), do: "ocr"
  defp short_tier("ANALYSIS_TIER_UNSPECIFIED"), do: "unspec"
  defp short_tier(other), do: String.slice(to_string(other), 0, 7)

  # ⛔ THE LINE THIS WHOLE TASK EXISTS TO PRODUCE, and it could not be written
  # before the tier was on the response. "Do we need the GPU?" is not answerable
  # from an accuracy score or from a latency curve — it is answerable from what
  # each tier COSTS for what it GETS RIGHT, which is one table.
  #
  # ⚠️ Reported per tier and never averaged across them. A single mean over a
  # 7ms barcode decode and a ~20s GPU inference is an artefact of the hit rate,
  # not a property of either path — the same reason the latency histogram is
  # tagged by tier rather than aggregated.
  defp report_cost_of_accuracy(results) do
    scored = Enum.reject(results, &Map.get(&1, :unscored, false))

    by_tier =
      scored
      |> Enum.filter(&Map.get(&1, :wall_ms))
      |> Enum.group_by(&short_tier(Map.get(&1, :tier)))

    if by_tier == %{} do
      Mix.shell().info(
        "\naccuracy per tier: no timing captured — the service returned no `tier`, " <>
          "so this run cannot say what each path cost for what it got right"
      )
    else
      Mix.shell().info(
        "\naccuracy and latency per tier (what each path costs for what it gets right):"
      )

      Enum.each(by_tier, fn {tier, rs} ->
        passed = Enum.count(rs, & &1.ok)
        walls = rs |> Enum.map(& &1.wall_ms) |> Enum.sort()
        median = Enum.at(walls, div(length(walls), 2))

        Mix.shell().info(
          "  #{String.pad_trailing(tier, 10)} #{passed}/#{length(rs)} correct   " <>
            "median #{median}ms   slowest #{List.last(walls)}ms"
        )
      end)
    end
  end

  defp report(results) do
    Mix.shell().info("\nvision eval — #{length(results)} image(s)\n")

    Enum.each(results, fn r ->
      mark =
        cond do
          Map.get(r, :unscored, false) -> "----"
          r.ok -> "ok  "
          true -> "FAIL"
        end

      Mix.shell().info(
        "  #{mark} #{String.pad_trailing(r.name, 18)} #{timing_column(r)} #{r.detail}"
      )
    end)

    report_cost_of_accuracy(results)

    Mix.shell().info("\nby stratum:")

    Enum.each(per_stratum(results), fn {stratum, counts} ->
      Mix.shell().info(
        "  #{String.pad_trailing(to_string(stratum), 20)} " <>
          "#{counts.passed}/#{counts.scored}" <>
          if(counts.unscored > 0, do: "  (#{counts.unscored} unscored)", else: "")
      )
    end)
  end

  @doc false
  # ⛔ REPORTED, NOT GATED, AND THE DIFFERENCE IS THE CORPUS SIZE. Six fixtures
  # cannot carry a per-stratum THRESHOLD — one image changing its mind moves a
  # stratum's score by a third, which reads as rigour and behaves as noise. But
  # a whole-corpus number hides WHERE a regression landed, and "the barcode tier
  # got worse while the VLM tier got better" is the single most useful sentence
  # this harness can produce for the redesign.
  #
  # ⚖️ So the breakdown is printed and recorded now, and becomes gateable when
  # the corpus reaches the size the corpus plan specifies.
  #
  # ⚠️ `scored` excludes the unscored, so a stratum whose fixtures all went
  # missing reads `0/0` with its unscored count beside it — not `0/3`, which
  # would be indistinguishable from a model that got every one wrong.
  def per_stratum(results) do
    results
    |> Enum.group_by(&Map.get(&1, :stratum, :unknown))
    |> Enum.map(fn {stratum, rows} ->
      unscored = Enum.count(rows, &Map.get(&1, :unscored, false))

      {stratum,
       %{
         passed: Enum.count(rows, & &1.ok),
         scored: length(rows) - unscored,
         unscored: unscored
       }}
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc false
  # ⚠️ Public for the same reason the baseline reader is: this is the decision a
  # deploy gate makes, and asserting it by running the task would need a live
  # vision service — which is how it came to have no test at all.
  def gate(results, record?, against_reference? \\ false) do
    passed = Enum.count(results, & &1.ok)
    total = length(results)
    unscored = Enum.count(results, &Map.get(&1, :unscored, false))
    Mix.shell().info("\nscore: #{passed}/#{total}")

    # An unscored case poisons both verdicts: the score can neither prove a
    # regression (the model never answered) nor clear the gate (the baseline
    # counts every case). Say that, in words deploy-stack.sh classifies as a
    # broken gate rather than a scored regression — it greps for REGRESSION.
    # ⬛ Strata merged in here rather than inside `model_identity/1`, which is
    # called from places that have a corpus size but no scored results.
    identity = total |> model_identity(results) |> Map.put(:strata, stratum_counts(results))

    # ⛔ WRITTEN BEFORE THE *UNSCORED* CHECK, NOT MERELY BEFORE THE VERDICT.
    # The write used to sit below this `Mix.raise`, so "written before the
    # verdict" was true of every baseline branch and false of the one outcome a
    # cold Modal service actually produces — an INCOMPLETE run left no record
    # at all, which is the run most worth looking at later.
    write_run_artefact(results, passed, total, unscored, identity)

    if unscored > 0 and not record? do
      Mix.raise(
        "eval.vision: INCOMPLETE — #{unscored} of #{total} case(s) could not be scored " <>
          "(the call failed; that is transport, not a model answer). " <>
          "No regression is claimed and no pass is granted on a partial score."
      )
    end

    baseline_file = baseline_file(against_reference?)
    baseline = read_baseline(baseline_file, identity)

    verdict(baseline, baseline_file, passed, total, identity, record?)
  end

  # ⚖️ THE DECISION, SPLIT OUT OF THE SCORING. `gate/2` counts and records;
  # this says yes or no. They were one function until it crossed the
  # complexity limit, and the split is the better shape regardless: the
  # counting is arithmetic, the verdict is policy, and only one of them has
  # five ways to refuse.
  defp verdict(_baseline, baseline_file, passed, total, identity, true) do
    # ⛔ UNBYPASSABLE, deliberately below every routing decision: whatever path
    # selected this file — the flag, EVAL_VISION_BASELINE_PATH, a future
    # caller — the 7B end-state reference is never written. Overwriting it
    # would silently make the accepted 4B regression the permanent bar.
    if Path.basename(baseline_file) == @reference_basename do
      Mix.raise(
        "eval.vision: refusing to write #{baseline_file} — the 7B end-state " <>
          "reference is read-only by protocol. Record the drop-in baseline instead."
      )
    end

    write_baseline(baseline_file, passed, total, identity)
    Mix.shell().info("recorded #{passed}/#{total} as the new baseline for #{identity.model}")
  end

  # ⬛ The comparison branches, split from the record path above so that adding
  # a refusal does not push the whole decision over the complexity limit — and
  # so the two halves read as what they are: one writes a fact, the other
  # judges one.
  defp verdict(baseline, _baseline_file, passed, total, identity, false) do
    cond do
      baseline == :absent ->
        Mix.raise(refusal(:absent, passed, total, identity, baseline))

      match?({:different_corpus, _}, baseline) ->
        {:different_corpus, recorded_total} = baseline

        Mix.raise(
          "eval.vision: THE CORPUS CHANGED SIZE — scored #{passed}/#{total}, against a " <>
            "baseline recorded over #{recorded_total} fixture(s). The two numbers are not " <>
            "comparable in either direction, so no regression is claimed and no pass is " <>
            "granted. Run `mix eval.vision --record`."
        )

      baseline == :unreadable ->
        Mix.raise(refusal(:unreadable, passed, total, identity, baseline))

      match?({:slice_regression, _}, baseline) ->
        {:slice_regression, dropped} = baseline
        Mix.raise(slice_refusal(dropped, passed, total))

      match?({:mismatch, nil}, baseline) ->
        Mix.raise(refusal(:legacy_baseline, passed, total, identity, baseline))

      match?({:mismatch, _}, baseline) ->
        Mix.raise(refusal(:other_model, passed, total, identity, baseline))

      elem(baseline, 1) > passed ->
        Mix.raise(refusal(:regression, passed, total, identity, baseline))

      true ->
        Mix.shell().info("no regression (baseline #{elem(baseline, 1)} for #{identity.model})")
    end
  end

  # ⚖️ THE REFUSALS LIVE TOGETHER, so the five ways this gate can decline are
  # readable side by side rather than scattered down a `cond`. They are the
  # whole of the help available at the moment one fires — a deploy gate's
  # message is read by someone who did not write it, under time pressure.
  defp refusal(:absent, passed, total, _identity, _baseline) do
    # ⛔ This used to print a note and exit 0 — a gate with nothing to compare
    # against reporting success, which is the house failure mode: the deploy
    # gate passed on every stack that had never recorded a baseline, and
    # "nothing is being gated" read as "nothing is wrong".
    "eval.vision: NO BASELINE — nothing to compare #{passed}/#{total} against. " <>
      "Run `mix eval.vision --record` to pin this score. A gate with no baseline " <>
      "grants no pass."
  end

  defp refusal(:unreadable, _passed, _total, _identity, _baseline) do
    "eval.vision: UNREADABLE BASELINE — the file exists and could not be parsed, " <>
      "which is not the same as having none. Fix or re-record it."
  end

  # ⚠️ A BASELINE RECORDED BEFORE BASELINES NAMED THEIR MODEL. The committed
  # file predates the keying, so it carries a score and no `model` — and
  # "recorded for nil" would send whoever hits it looking for a model called
  # nil. It cannot support a no-regression claim for ANY model, which is the
  # thing to say.
  defp refusal(:legacy_baseline, passed, total, identity, _baseline) do
    "eval.vision: THE BASELINE DOES NOT SAY WHICH MODEL IT DESCRIBES — scored " <>
      "#{passed}/#{total} as #{identity.model}, against a baseline recorded " <>
      "before baselines were keyed by model. A score is a fact about a model, so " <>
      "this one cannot support a no-regression claim for any of them. " <>
      "Run `mix eval.vision --record` against the deployed service to replace it."
  end

  defp refusal(:other_model, passed, total, identity, {:mismatch, recorded_model}) do
    "eval.vision: NO BASELINE FOR THIS MODEL — scored #{passed}/#{total} as " <>
      "#{identity.model}, but the baseline was recorded for " <>
      "#{inspect(recorded_model)}. A new architecture earns its own baseline " <>
      "rather than inheriting one that describes a different system. " <>
      "Run `mix eval.vision --record`."
  end

  defp refusal(:regression, passed, total, identity, baseline) do
    "eval.vision: REGRESSION — scored #{passed}/#{total}, baseline is " <>
      "#{elem(baseline, 1)} for #{identity.model}. " <>
      "Something the vision service used to get right it now gets wrong."
  end

  # ⛔ OVERRIDABLE, BECAUSE `Application.app_dir/1` REACHES THE TRACKED FILE.
  #
  # In a Mix project `_build/<env>/lib/core/priv` is a SYMLINK to
  # `apps/core/priv`, so a `--record` run under test does not write a build
  # copy — it writes the committed `vision_baseline.json`. One such run
  # replaced the real 6/6 baseline with `1/1` for a model named
  # `a-model-with-no-baseline--576460752303423033`, and the only reason it was
  # noticed is that `git status` showed the file dirty.
  #
  # ⚠️ A test that can overwrite a tracked artefact is worse than a failing
  # test: it corrupts the gate it is checking, and the corruption outlives the
  # run. `EVAL_VISION_BASELINE_PATH` is how the suite keeps its recording in a
  # temp directory; nothing sets it in production, where the app-dir path is
  # the right one.
  defp baseline_file(against_reference?) do
    if against_reference? do
      # The end-state bar: the full cascade answers to the 7B per-stratum
      # reference, not to whatever drop-in baseline is current.
      Path.join(Application.app_dir(:core), @reference_path)
    else
      System.get_env("EVAL_VISION_BASELINE_PATH") ||
        Path.join(Application.app_dir(:core), @baseline_path)
    end
  end

  @doc false
  # ⛔ THE BASELINE IS KEYED BY MODEL IDENTITY, and that is the whole point of
  # this function rather than a detail of it.
  #
  # A score is a fact about a MODEL, not about the corpus. Reading only
  # `"passed"` meant a new architecture inherited the VLM's number — so the
  # first candidate for the vision redesign would have been gated against a
  # baseline describing a different system, and either cleared or failed for a
  # reason that had nothing to do with it.
  #
  # ⚖️ An identity mismatch is NOT a regression. It means "nothing to compare
  # against", which is the `:no_baseline` case — a new model earns its own
  # baseline rather than borrowing one.
  def baseline_for(body, identity) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"passed" => passed} = recorded} ->
        cond do
          # ⛔ `modal_app` IS PROVENANCE, NOT IDENTITY — and keeping it in the
          # key made the file unable to hold a true answer at all.
          #
          # `MODAL_APP` is `thestacks-vision` in production and an EPHEMERAL
          # per-branch URL on a preview. With the URL in the key, one file could
          # describe only one environment: each `--record` destroyed the other's
          # and whichever deployed next halted as a broken gate. Demonstrated,
          # not predicted — a full `just ci` wrote
          # `…thestacks-vision-refactor-vision-rede-df1ee4.us-east.modal.run`
          # into its artefact and the same run's cleanup then deleted that
          # deployment. So the baseline the gate was asking for could not
          # usefully be recorded: every preview would pin one to a dead URL and
          # production would reject it.
          #
          # ⚖️ A score is a fact about a MODEL on a CORPUS. Both of those are
          # still in the key. Where it was served is recorded in the file as
          # metadata, printed when the gate refuses, and compared against
          # nothing — which is what provenance is for.
          Map.get(recorded, "model") != identity.model ->
            {:mismatch, Map.get(recorded, "model")}

          # ⛔ KEYED TO THE CORPUS TOO, NOT JUST THE MODEL. `total` was written
          # and never read, so a baseline of 6/6 cleared an 8-fixture run
          # scoring 6 — **both new negatives could fail and the gate would
          # report no regression.** Shrink the corpus instead and a perfect
          # score reads as a regression. A score is a fact about a model AND the
          # set it was scored on.
          #
          # ⚖️ A changed corpus is `:different_corpus`, not a regression: the
          # old number cannot be compared to the new one in either direction, so
          # saying "regressed" would be a claim the data does not support.
          Map.get(recorded, "total") != Map.get(identity, :total) ->
            {:different_corpus, Map.get(recorded, "total")}

          # ⬛ A SLICE REGRESSION IS A REGRESSION, EVEN WHEN THE TOTAL RISES.
          # Checked before the total, because the total is the number that
          # hides it: reporting "no regression, 67 vs 57" while a healthy
          # stratum fell by 18 points is precisely the blindness this gate
          # exists to remove.
          (dropped = slice_regressions(recorded, identity)) != [] ->
            {:slice_regression, dropped}

          true ->
            {:ok, passed}
        end

      _ ->
        :unreadable
    end
  end

  defp slice_refusal(dropped, passed, total) do
    lines =
      Enum.map_join(dropped, "\n  ", fn {stratum, was, now, of} ->
        "#{stratum}: #{was}/#{of} -> #{now}/#{of}"
      end)

    "eval.vision: A STRATUM REGRESSED, scored #{passed}/#{total} overall.\n  " <>
      lines <>
      "\n\nThe overall score is not the gate. A change that helps one stratum and " <>
      "breaks another can raise the total while making the system worse for the readers " <>
      "in the broken slice. If this trade is deliberate, re-record with `--record` and " <>
      "say in the commit which slice was sold and for what."
  end

  # String keys, because this round-trips through JSON and a baseline read back
  # from disk has string keys either way — building it with atoms here would
  # make the recorded and the loaded shapes differ in a way only the second run
  # notices.
  defp stratum_counts(results) do
    results
    |> Enum.group_by(&(Map.get(&1, :stratum) || "unknown"))
    |> Map.new(fn {stratum, cases} ->
      {to_string(stratum), %{passed: Enum.count(cases, & &1.ok), total: length(cases)}}
    end)
  end

  # ⚠️ ONLY STRATA PRESENT IN BOTH ARE COMPARED. A corpus gains strata over
  # time, and a stratum the baseline never scored is not a regression — it is
  # new information. Silently treating it as 0 -> n would make every corpus
  # growth look like an improvement, which is the mirror of the bug this
  # guards.
  defp slice_regressions(recorded, identity) do
    was = Map.get(recorded, "strata") || %{}
    now = Map.get(identity, :strata) || %{}

    for {stratum, %{"passed" => before_n, "total" => before_of}} <- was,
        %{passed: after_n, total: after_of} = Map.get(now, stratum, %{passed: nil, total: nil}),
        after_n != nil,
        # A stratum whose size changed is not comparable, for the same reason
        # the whole corpus is not when its total moves.
        before_of == after_of,
        after_n < before_n do
      {stratum, before_n, after_n, before_of}
    end
  end

  defp read_baseline(file, identity) do
    case File.read(file) do
      {:ok, body} -> baseline_for(body, identity)
      {:error, _} -> :absent
    end
  end

  defp write_baseline(file, passed, total, identity) do
    File.mkdir_p!(Path.dirname(file))

    File.write!(
      file,
      Jason.encode!(
        %{
          passed: passed,
          total: total,
          # ⛔ PER-STRATUM, BECAUSE A TOTAL CANNOT SEE A SLICE COLLAPSE.
          # A prompt change once moved the total from 57/87 to 67/122 — which
          # reads as progress — while `clear_cover` went 20/22 to 2/22 and the
          # model stopped returning titles at all. The total rose because a
          # different stratum improved. Recording the slices is what makes the
          # regression nameable.
          strata: identity.strata,
          model: identity.model,
          modal_app: identity.modal_app,
          recorded_at: DateTime.utc_now()
        },
        pretty: true
      )
    )
  end

  # ⚖️ The path is overridable so CI can collect it as a build artefact and a
  # test can write somewhere disposable; it defaults beside the baseline, which
  # is where someone looking for "what happened last run" would think to look.
  defp write_run_artefact(results, passed, total, unscored, identity) do
    file =
      System.get_env("EVAL_VISION_RESULT_PATH") ||
        Path.join(Application.app_dir(:core), "priv/eval/vision_last_run.json")

    payload = %{
      model: identity.model,
      modal_app: identity.modal_app,
      passed: passed,
      total: total,
      unscored: unscored,
      # How wide the run was driven. Latency rows from runs with different
      # widths are not comparable — queueing inside a shared container
      # inflates per-case wall time — and this field is what stops that
      # comparison happening unknowingly.
      concurrency: eval_concurrency(),
      ran_at: DateTime.utc_now(),
      per_stratum:
        Map.new(per_stratum(results), fn {stratum, counts} -> {to_string(stratum), counts} end),
      cases:
        Enum.map(results, fn r ->
          # ⛔ THE MEASUREMENTS WERE CAPTURED AND DROPPED. `tier`, `timings_ms`,
          # `gpu_cold` and `wall_ms` are all read off the response above and
          # none of them reached this payload, so every run recorded whether a
          # book was identified and nothing about what it cost. The `gpu_cold`
          # line even carries a comment about fixing a silent-nil bug in a
          # value nothing consumed.
          #
          # ⚖️ This is what makes a cost-and-latency decomposition possible at
          # all. PromEx counters live in the memory of one node and a preview
          # wipes them on every deploy, so a p95 cannot be taken from them —
          # whereas these artefacts accumulate on disk across runs. A
          # distribution needs samples that outlive the process that produced
          # them, and this is the only place in the system that has any.
          %{
            name: r.name,
            stratum: Map.get(r, :stratum, :unknown),
            ok: r.ok,
            unscored: Map.get(r, :unscored, false),
            detail: r.detail,
            tier: Map.get(r, :tier),
            timings_ms: Map.get(r, :timings_ms),
            gpu_cold: Map.get(r, :gpu_cold),
            wall_ms: Map.get(r, :wall_ms),
            ocr_attempt: Map.get(r, :ocr_attempt),
            expect_title: Map.get(r, :expect_title),
            expect_isbn: Map.get(r, :expect_isbn)
          }
        end)
    }

    File.mkdir_p!(Path.dirname(file))
    File.write!(file, Jason.encode!(payload, pretty: true))
    Mix.shell().info("\nrun recorded to #{file}")
  rescue
    # ⚠️ A record that cannot be written must not take the gate down with it.
    # The verdict is the task's job; the artefact is for whoever reads it later.
    error ->
      Mix.shell().info("could not write the run artefact: #{inspect(error)}")
      :ok
  end

  # ⚖️ Stashed in the process dictionary rather than threaded through
  # `score_image/1`'s return, because it is the same answer for every image in
  # a run and threading it would widen three signatures to carry a constant.
  # The task is a single sequential process; this is not shared state.
  @model_used_key {__MODULE__, :model_used}

  defp record_model_used(nil), do: :ok
  defp record_model_used(model), do: Process.put(@model_used_key, model)

  # The model each scored result carries, which — unlike the process dictionary
  # `record_model_used` writes — survives the `Task.async_stream` worker boundary
  # a concurrent run scores in. A run drives SEVERAL tiers (the VLM plus the CPU
  # barcode/OCR pre-passes), each naming ITSELF, so the first result is whichever
  # tier answered the first image ("local_ocr" for a barcode). The run's identity
  # is the ARCHITECTURE being gated — the VLM, which answers the overwhelming
  # majority of images — so the MOST FREQUENT model_used is the robust pick, with
  # no coupling to tier names.
  defp model_from_results(results) do
    results
    |> Enum.map(&Map.get(&1, :model_used))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      models -> models |> Enum.frequencies() |> Enum.max_by(&elem(&1, 1)) |> elem(0)
    end
  end

  @doc false
  # ⛔ WHAT ACTUALLY ANSWERED, taken from the service's own `model_used` rather
  # than from config.
  #
  # This read `:core, :vision_model`, which is set **nowhere in this
  # repository** — only by a test. So every real run scored as `"unknown"`, and
  # the baseline was still inherited by anything deployed to the same app: the
  # keying was true in the test suite and false in every environment. The gate
  # said so itself on each run and nobody read it.
  #
  # ⚠️ Falls back to the config key and then to `"unknown"`, because
  # `model_identity/0` is also called when no image has been scored yet — by
  # `--record` on an empty selection, and by the suite. A run that reached the
  # service overwrites it with the truth.
  def model_identity(total, results \\ []) do
    %{
      model:
        model_from_results(results) ||
          Process.get(@model_used_key) ||
          Application.get_env(:core, :vision_model) ||
          "unknown",
      modal_app: Application.get_env(:core, :vision_service_url, "unknown"),
      # ⛔ PASSED IN, WHERE IT USED TO COME FROM THE PROCESS DICTIONARY — and the
      # dictionary version was wrong in a way my own tests hid.
      #
      # It read `Process.get(@corpus_size_key)`, set once at corpus selection.
      # A direct `gate/2` call never set it, so the identity carried `nil` while
      # a REAL baseline — written by `write_baseline/4`, which always records
      # `total` — carried a number. Measured: a real artefact against a direct
      # identity gives `{:different_corpus, 6}` where a hand-written fixture
      # gives `{:ok, 6}`.
      #
      # ⚠️ And my test fixtures were written as `"total" => nil` specifically to
      # dodge that, which is a shape `write_baseline/4` never emits — so the
      # suite agreed with a file the task cannot produce. Threading the value
      # deletes the key, the fixture workaround, and the comment that claimed a
      # nil on both sides was harmless. `length(results)` is already in scope at
      # the only call site and equals the corpus length by construction.
      total: total
    }
  end
end
