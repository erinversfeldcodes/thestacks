defmodule Stacks.Moderation do
  @moduledoc """
      Moderation pipeline for uploaded book images: is_book? → extract_all →
      store (resolve ISBNs, store each book as `public`). Age-gating is NOT
      decided here — only a human marks a book adults-only.

      Sidecar contract: POST /analyze → `{classification, confidence, books:
      [{title, author, potential_isbns, raw_text, confidence}], model_used}` —
      one call answering both questions. Context carries `image_url`
      (preferred, presigned) or `image_b64` (legacy).

      ⚠️ This described two endpoints, `/classify` and `/extract`, until
      2026-10-15, while the code below already called `"analyze"`. They were
      superseded for measured reasons — a second HTTP round-trip and a second
      cold-container start cost 2-4s of the p95 — and deleted with the
      cover-verification loop.
  """

  require Logger

  alias Stacks.AI.Client, as: AIClient
  alias Stacks.AI.VisionError
  alias Stacks.Books
  alias Stacks.Books.ISBN
  alias Stacks.Books.ISBNResolver
  alias Stacks.Workers.EnrichBookJob

  @typedoc """
    Closed set of reasons the pipeline fails, following the convention
    `Stacks.Books.ISBNResolver.error_reason/0` documents: the underlying client's
    closed set, extended with the two determinations this layer makes itself.

    `:not_a_book` and `:isbn_not_found` are conclusions about the image, so the
    worker cancels on them. Everything else is a `Stacks.AI.VisionError.t/0` and
    carries its own determination.

    `:resolver_unavailable` is the exception that proves the rule: it is a
    conclusion about neither the image nor the vision service, but about Open
    Library / Google Books. It deliberately stays OUTSIDE
    `Stacks.AI.VisionError.t/0` so the routing below treats it as a fault — which
    is what it is.

    Adding a reason here means deciding, in `Stacks.Workers.IdentifyBookJob`,
    whether it is a determination or a fault: `classify_failure/1` routes it, and
    `rejection_token/1` names what the reader is told. Neither guesses — a reason
    outside `Stacks.AI.VisionError.t/0` is retried and reported as
    `processing_failed`, which is the safe answer, not a silent one.
  """
  @type failure_reason ::
          Stacks.AI.VisionError.t()
          | :not_a_book
          | :isbn_not_found
          | :resolver_unavailable

  @typedoc """
    Pipeline result. The success shape carries both the resolved books and any
    candidates that failed to resolve so observability events can be emitted
    per-failure rather than silently dropped. `rejected` is a list of
    `{isbn_or_title, reason}` tuples (the first element is the candidate's
    potential ISBN if available, otherwise its title).
  """
  @type pipeline_result ::
          {:ok,
           %{
             :resolved => [Stacks.Books.Book.t()],
             :rejected => [{String.t(), atom()}],
             optional(:cold) => boolean()
           }}
          | {:error, failure_reason()}

  @doc """
      Runs the full pipeline for one image. `context` needs `image_url`
      (preferred) or `image_b64`, plus `user_id`/`image_id` for logging.
      Returns `{:ok, %{resolved: books, rejected: [{candidate_id, reason}]}}`
      when at least one book resolved — `rejected` surfaces per-candidate
      failures in multi-book images for observability — or `{:error, reason}`
      when nothing resolved or the image is not a book.
  """
  @spec run_pipeline(map()) :: pipeline_result()
  def run_pipeline(%{image_url: image_url} = context) do
    dispatch_pipeline(build_payload(%{image_url: image_url}, context), context)
  end

  def run_pipeline(%{image_b64: image_b64} = context) do
    dispatch_pipeline(build_payload(%{image: image_b64}, context), context)
  end

  defp dispatch_pipeline(payload, context) do
    if cpu_first_enabled?() and not retry_with_exclusions?(context) do
      cpu_first(payload, context)
    else
      analyze(payload, context)
    end
  end

  # ⬛ A REJECTION IS A MISS. The cascade's rule is "GPU only on a miss", and a
  # reader rejecting an answer is the strongest miss signal there is — yet the
  # first live drive watched a partial OCR title ("BOOK of the DEAD") resolve
  # three different wrong-but-real books across three attempts while the GPU
  # never woke: the retry re-entered the same cheap tier with one more
  # exclusion, marching down the catalogue's same-title ranking. So ANY retry
  # carrying exclusions skips the whole CPU pass — barcode included, by
  # decision: a rejected barcode answer would be exclusion-filtered anyway,
  # and one rare extra GPU call is cheaper than a second code path.
  defp retry_with_exclusions?(context) do
    Map.get(context, :excluded_isbns, []) != [] or
      Map.get(context, :excluded_books, []) != []
  end

  defp cpu_first_enabled? do
    Application.get_env(:core, :cpu_first_identification, false)
  end

  # ⬛ THE CPU-FIRST CASCADE ORDER (`:cpu_first_identification`): one cpu_only
  # call answers with whatever the CPU tiers read, and the GPU wakes ONLY for
  # images the CPU could not resolve. A cpu_only response makes no
  # classification claim (the classify guard is a GPU step), so it is never
  # routed through the book/not-book branch — the two outcomes read here are
  # structural: a checksum'd barcode ISBN, or a cover-text read the catalogue
  # search resolves and the ISBN gate verifies. Both produce FINAL answers;
  # everything else falls through to the full (GPU) analyze with the same
  # payload. The old single-call order stays reachable with the flag off for
  # one release, then this branch becomes the only one.
  # proto-enum-coverage: AnalysisTier ignore ANALYSIS_TIER_OCR — a cpu_only
  # response never carries it: the sidecar answers tier UNSPECIFIED on a read
  # (OCR appears only when the full-path short-circuit answers), and any
  # non-barcode tier flows through the generic read/escalate clause by design.
  # proto-enum-coverage: AnalysisTier ignore ANALYSIS_TIER_VLM_CLASSIFY — no
  # GPU runs on a cpu_only request, so a VLM tier here is structurally
  # impossible; the catch-all clause escalates safely if the contract drifts.
  # proto-enum-coverage: AnalysisTier ignore ANALYSIS_TIER_VLM_EXTRACT — same:
  # a cpu_only response cannot carry a VLM tier; drift lands in the catch-all.
  defp cpu_first(payload, context) do
    case AIClient.call_vision("analyze", Map.put(payload, :cpu_only, true)) do
      {:ok, %{"tier" => "ANALYSIS_TIER_BARCODE", "books" => books} = resp}
      when is_list(books) and books != [] ->
        cpu_barcode_answer(books, resp, payload, context)

      {:ok, resp} ->
        cpu_read_answer(resp, payload, context)

      {:error, reason} ->
        # The CPU pass is an optimisation; its failure must not cost the
        # reader an identification the GPU path could still deliver.
        Logger.warning(
          "Moderation: cpu_only pass failed (#{inspect(reason)}); running full analyze"
        )

        analyze(payload, context)
    end
  end

  defp cpu_barcode_answer(books, resp, payload, context) do
    ctx = Map.put(context, :vision_model_used, Map.get(resp, "model_used"))

    case resolve_and_store_all(books, ctx) do
      {:ok, _} = resolved ->
        # A checksum-valid, catalogue-resolved barcode IS a book determination,
        # counted here (the classifier never ran) so classification outcomes stay
        # comparable across cascade orders. ONLY on the success branch: on a miss
        # the escalated analyze/2 emits its own classification, so emitting here
        # too would double-count one image, defeating that very comparison.
        emit_classification(:book)
        put_cold(resolved, resp)

      _miss ->
        # A checksum-valid barcode that no catalogue resolves is a CPU MISS,
        # not a terminal rejection — the GPU may still read the cover. The
        # single-call order had no later tier to try; this one does, and
        # falling through is its whole point.
        analyze(payload, context)
    end
  end

  defp cpu_read_answer(resp, payload, context) do
    # ⛔ OFF BY DEFAULT, measured not assumed: the first full cascade eval
    # (2026-11-20) scored cpu-title-as-FINAL net-negative — clear_cover fell
    # 22/22 → 6/22 (easy OCR intercepts the model's best stratum with
    # wrong-but-real books) and three NEGATIVES were identified as books
    # (a CPU-final answer never meets the classify guard). The same run
    # proved the tier's promise — illegible rose 1/10 → 8/10 — so the flag
    # stays, and flips back when the acceptance design can tell a partial
    # title from an identification (the improve-first sequence the owner
    # ruled). Barcode answers are untouched: a checksum is identity, a
    # resolved title is only existence.
    with true <- cpu_title_resolution_enabled?(),
         [_ | _] = candidates <- cpu_read_candidates(resp) do
      ctx = Map.put(context, :vision_model_used, cpu_engine(resp))
      cpu_resolve_or_escalate(candidates, ctx, resp, payload, context)
    else
      _ -> analyze(payload, context)
    end
  end

  defp cpu_title_resolution_enabled? do
    Application.get_env(:core, :cpu_title_resolution, false)
  end

  defp cpu_resolve_or_escalate(candidates, ctx, resp, payload, context) do
    case resolve_and_store_all(candidates, ctx) do
      {:ok, _} = resolved ->
        # The classifier never ran, but a catalogue-resolved, ISBN-verified
        # read IS a book determination — counted so the classification
        # outcomes stay comparable across cascade orders.
        emit_classification(:book)
        put_cold(resolved, resp)

      _miss ->
        analyze(payload, context)
    end
  end

  # The read becomes ONE candidate for the existing resolution seam — the same
  # seam VLM candidates pass through, so the checksum, the ISBN/title
  # cross-check, the scorer's plausibility floor and the ISBN hard gate all
  # apply unchanged. Bag-of-words by shape: `raw_text` carries every word the
  # engine read, and the resolver builds keyword queries from it even when no
  # title line was picked out.
  #
  # ⚖️ Deliberately NO "confidence" key: `check_confidence/2` would gate it on
  # `enrichment_confidence_threshold`, and a model-confidence threshold is
  # exactly the gate vocabulary the cascade ruling bans — the measured 0.95
  # that was read off the wrong object. Acceptance here is structural only.
  defp cpu_read_candidates(%{"ocr_attempt" => %{"raw_text" => raw} = attempt})
       when is_binary(raw) and raw != "" do
    [
      %{
        "title" => Map.get(attempt, "title"),
        "author" => Map.get(attempt, "author"),
        "raw_text" => raw,
        "potential_isbns" => []
      }
    ]
  end

  defp cpu_read_candidates(_), do: []

  defp cpu_engine(%{"ocr_attempt" => %{"engine" => engine}})
       when is_binary(engine) and engine != "",
       do: engine

  defp cpu_engine(_), do: "cpu_only"

  # ⬛ THE WARM/COLD FACT, carried on the answer. `cold: true` means a GPU
  # container on this answer's path reported a cold start — the fact the
  # ruled warm p95 ≤ 10s threshold conditions on. GPU dispatches ONLY, never
  # `sidecar_cold` (the client's cost telemetry documents why: a restarted
  # FastAPI container owes no GPU tail), so a CPU-resolved answer is warm by
  # definition — there is no GPU physics in it. Added as a subset key so every
  # existing `%{resolved: _, rejected: _}` match keeps working.
  defp put_cold({:ok, summary}, resp) when is_map(summary),
    do: {:ok, Map.put(summary, :cold, gpu_cold?(resp))}

  defp put_cold(other, _resp), do: other

  defp gpu_cold?(%{"gpu_dispatches" => dispatches}) when is_list(dispatches),
    do: Enum.any?(dispatches, &(Map.get(&1, "cold") == true))

  defp gpu_cold?(_resp), do: false

  defp build_payload(base, context) do
    case Map.get(context, :excluded_books) do
      list when is_list(list) and list != [] -> Map.put(base, :excluded_books, list)
      _ -> base
    end
  end

  defp analyze(payload, context) do
    case AIClient.call_vision("analyze", payload) do
      {:ok, %{"classification" => "CLASSIFICATION_RESULT_BOOK", "books" => []} = resp} ->
        emit_classification(:book)
        backtext_rescue(payload, context, resp)

      {:ok, %{"classification" => "CLASSIFICATION_RESULT_BOOK", "books" => books} = resp}
      when is_list(books) ->
        emit_classification(:book)
        Logger.info("Moderation: /analyze returned #{length(books)} candidate(s)")
        # The READ, per candidate, before any resolution touches it: a wrong
        # stored book can come from the model reading a book into existence
        # (it knows an author's other works) or from the resolver picking the
        # wrong work for a correct read — and only this line can tell the two
        # apart afterwards. Titles and authors only; never raw_text.
        Enum.each(Enum.with_index(books), fn {b, i} ->
          Logger.info(
            "Moderation: candidate #{i} read title=#{inspect(b["title"])} " <>
              "author=#{inspect(b["author"])}"
          )
        end)

        context_with_source =
          Map.put(context, :vision_model_used, Map.get(resp, "model_used"))

        books |> resolve_and_store_all(context_with_source) |> put_cold(resp)

      {:ok, %{"classification" => classification}} ->
        emit_classification(classification_outcome(classification))
        {:error, :not_a_book}

      {:error, reason} ->
        {:error, reason}

      {:ok, other} ->
        Logger.error(
          "Moderation: /analyze returned an unrecognised response shape " <>
            "(keys: #{inspect(other |> Map.keys() |> Enum.sort())})"
        )

        {:error, VisionError.from_transport(:unrecognised_response)}
    end
  end

  # One photo must not store two editions of one WORK because the model read
  # the same cover twice with a one-letter wobble ("Klara"/"Clara" and the Sun,
  # both Ishiguro, resolved to two different editions and both stored). Merge
  # requires BOTH a near-identical title AND agreeing authors — Batuman's and
  # Dostoevsky's The Idiot share a title and must never merge. The higher
  # confidence reading survives.
  defp merge_near_duplicate_candidates(candidates) do
    Enum.reduce(candidates, [], fn candidate, kept ->
      case Enum.split_with(kept, &near_duplicate?(&1, candidate)) do
        {[], _} -> [candidate | kept]
        {[twin], rest} -> [higher_confidence(twin, candidate) | rest]
        {twins, rest} -> [Enum.reduce(twins, candidate, &higher_confidence/2) | rest]
      end
    end)
    |> Enum.reverse()
  end

  defp near_duplicate?(a, b) do
    with ta when is_binary(ta) <- normalise_nullish_text(a["title"]),
         tb when is_binary(tb) <- normalise_nullish_text(b["title"]),
         aa when is_binary(aa) <- normalise_author(a["author"]),
         ab when is_binary(ab) <- normalise_author(b["author"]) do
      String.jaro_distance(String.downcase(ta), String.downcase(tb)) >= 0.92 and
        String.jaro_distance(String.downcase(aa), String.downcase(ab)) >= 0.9
    else
      _ -> false
    end
  end

  defp higher_confidence(a, b) do
    if (candidate_confidence(a) || 0) >= (candidate_confidence(b) || 0), do: a, else: b
  end

  @rescue_source "backtext_rescue"

  # BACK-COVER RESCUE (`BACKTEXT_RESCUE`, default OFF). The hostile_title
  # failures are back covers: the extract classifies BOOK, finds nothing
  # title-shaped, and returns [] — discarding the blurb and the printed ISBN
  # line it was looking at. This asks the sidecar to TRANSCRIBE that text (a
  # SEPARATE ask: the 2026-11-13 attempt to request ISBNs inside the global
  # extract prompt collapsed clear_cover, so that prompt stays untouched and
  # this fires only on an empty extract) and feeds the claims through the
  # normal gauntlet: check digit on the ISBN, title search + scorer on the
  # title, Google Books full-text on the blurb — and EVERY rescue candidate
  # must clear the cover-corroboration gate before it stores, because a
  # transcription claim has no barcode behind it.
  defp backtext_rescue(payload, context, resp) do
    with true <- backtext_rescue_enabled?(),
         image when is_binary(image) and image != "" <- Map.get(payload, :image),
         {:ok, read} <- AIClient.read_back_text(image) do
      context_with_source = Map.put(context, :vision_model_used, Map.get(resp, "model_used"))
      rescue_resolve(read, context_with_source, resp)
    else
      _ -> {:error, :isbn_not_found}
    end
  end

  defp rescue_resolve(read, context, resp) do
    case rescue_candidates(read) do
      [] ->
        blurb_fallback(read, context, resp)

      candidates ->
        Logger.info("Moderation: back-text rescue trying #{length(candidates)} candidate(s)")

        case candidates |> resolve_and_store_all(context) |> put_cold(resp) do
          {:error, :isbn_not_found} -> blurb_fallback(read, context, resp)
          outcome -> outcome
        end
    end
  end

  defp rescue_candidates(read),
    do: rescue_isbn_candidate(read) ++ rescue_title_candidate(read)

  defp rescue_isbn_candidate(%{"isbn_text" => text}) when is_binary(text) and text != "" do
    stripped = String.replace(text, ~r/[\s-]/, "")

    if ISBN.valid_isbn_checksum?(stripped) do
      [rescue_candidate(%{"potential_isbns" => [stripped]})]
    else
      Logger.info(
        "Moderation: rescue read ISBN #{inspect(text)} that fails its check digit — discarded"
      )

      []
    end
  end

  defp rescue_isbn_candidate(_), do: []

  defp rescue_title_candidate(%{"title" => title} = read) do
    case normalise_nullish_text(title) do
      read_title when is_binary(read_title) and read_title != "" ->
        [
          rescue_candidate(%{
            "title" => read_title,
            "author" => normalise_nullish_text(read["author"]),
            "raw_text" => normalise_nullish_text(read["raw_text"])
          })
        ]

      _ ->
        []
    end
  end

  defp rescue_title_candidate(_), do: []

  defp rescue_candidate(fields) do
    Map.merge(
      %{
        "title" => nil,
        "author" => nil,
        "raw_text" => nil,
        "potential_isbns" => [],
        "source" => @rescue_source
      },
      fields
    )
  end

  defp rescue_candidate?(candidate), do: candidate["source"] == @rescue_source

  # The blurb tier: a distinctive opening phrase of the transcribed back text,
  # searched FULL-TEXT on Google Books. Guesses are tried ONE AT A TIME and
  # each must survive the whole pipeline (title search, scorer, cover gate) —
  # first survivor wins, so one photo never stores two blurb guesses.
  defp blurb_fallback(read, context, resp) do
    with phrase when is_binary(phrase) <- blurb_phrase(read["raw_text"]),
         [_ | _] = guesses <- ISBNResolver.fulltext_candidates(phrase) do
      Logger.info("Moderation: blurb search returned #{length(guesses)} guess(es)")
      first_resolving(guesses, context, resp)
    else
      _ -> {:error, :isbn_not_found}
    end
  end

  defp first_resolving([], _context, _resp), do: {:error, :isbn_not_found}

  defp first_resolving([guess | rest], context, resp) do
    candidate = rescue_candidate(%{"title" => guess.title, "author" => guess.author})

    case [candidate] |> resolve_and_store_all(context) |> put_cold(resp) do
      {:ok, _} = resolved -> resolved
      _ -> first_resolving(rest, context, resp)
    end
  end

  defp blurb_phrase(raw) when is_binary(raw) do
    raw
    |> String.split(~r/\n+/)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 |> String.split() |> length() >= 6))
    |> Enum.max_by(&String.length/1, fn -> nil end)
    |> blurb_opening()
  end

  defp blurb_phrase(_), do: nil

  defp blurb_opening(nil), do: nil
  defp blurb_opening(line), do: line |> String.split() |> Enum.take(10) |> Enum.join(" ")

  defp backtext_rescue_enabled? do
    Application.get_env(:core, :backtext_rescue, System.get_env("BACKTEXT_RESCUE") != "0")
  end

  defp emit_classification(outcome) do
    :telemetry.execute([:stacks, :moderation, :classification], %{count: 1}, %{outcome: outcome})
  end

  defp classification_outcome("CLASSIFICATION_RESULT_BOOK"), do: :book
  defp classification_outcome("CLASSIFICATION_RESULT_NOT_BOOK"), do: :not_a_book
  defp classification_outcome("CLASSIFICATION_RESULT_AMBIGUOUS"), do: :ambiguous
  defp classification_outcome(_), do: :unknown

  defp expand_compound_candidates(candidates) do
    Enum.flat_map(candidates, fn candidate ->
      title = candidate["title"] || ""

      case String.split(title, ~r/\s+OR\s+/, parts: 2) do
        [part1, part2] ->
          :telemetry.execute(
            [:stacks, :moderation, :compound_expansion],
            %{count: 1, parts: 2},
            %{}
          )

          [
            Map.put(candidate, "title", String.trim(part1)),
            Map.put(candidate, "title", String.trim(part2))
          ]

        _ ->
          [candidate]
      end
    end)
  end

  defp resolve_and_store_all(candidates, context) do
    Stacks.Telemetry.phase(
      :isbn_resolution,
      %{upload_id: Map.get(context, :image_id), candidate_count: length(candidates)},
      fn -> do_resolve_and_store_all(candidates, context) end
    )
  end

  defp do_resolve_and_store_all(candidates, context) do
    excluded_isbns = Map.get(context, :excluded_isbns, [])

    expanded =
      candidates
      |> expand_compound_candidates()
      |> merge_near_duplicate_candidates()
      |> drop_excluded_isbn_candidates(excluded_isbns)

    concurrency = max(length(expanded), 1)
    # Cover-SELECT reads this: "one photo, one book" is the only shape where
    # comparing the photo to a candidate's cover is a well-posed question.
    context = Map.put(context, :candidate_count, length(expanded))
    context = hydrate_photo(context, expanded)

    outcomes =
      expanded
      |> Enum.with_index(1)
      |> Task.async_stream(
        fn {candidate, idx} -> resolve_and_store(candidate, idx, context) end,
        timeout: AIClient.receive_timeout_ms(),
        max_concurrency: concurrency,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, outcome} ->
          outcome

        {:exit, reason} ->
          Logger.warning("Moderation: candidate task exited: #{inspect(reason)}")
          {:rejected, "unknown", :task_exit}
      end)

    Enum.each(outcomes, &emit_resolution_outcome/1)

    # Canonical, deterministic order for a multi-book result. The VLM lists the
    # books it finds in a non-deterministic order run-to-run, and the async
    # resolver can complete them in any order on top of that — so the identified
    # set was a moving target for the repeatability gate and for diffs. Order by
    # the resolved (canonical) ISBN, the stable identity each book was accepted
    # under, so the same photo yields the same order every time.
    resolved =
      for {:resolved, isbn, book} <- outcomes, do: {isbn, book}

    resolved =
      resolved
      |> Enum.sort_by(fn {isbn, _book} -> normalise_isbn(isbn) end)
      |> Enum.map(fn {_isbn, book} -> book end)

    rejected = for {:rejected, candidate_id, reason} <- outcomes, do: {candidate_id, reason}

    case resolved do
      [] -> {:error, no_resolution_reason(outcomes)}
      _ -> {:ok, %{resolved: resolved, rejected: rejected}}
    end
  end

  defp no_resolution_reason([]), do: :isbn_not_found

  defp no_resolution_reason(outcomes) do
    if Enum.all?(outcomes, &match?({:rejected, _id, :resolver_unavailable}, &1)),
      do: :resolver_unavailable,
      else: :isbn_not_found
  end

  @resolution_reasons [
    :isbn_not_found,
    :low_confidence,
    :invalid_book,
    :resolver_unavailable,
    :store_failed,
    :task_exit
  ]

  defp emit_resolution_outcome({:resolved, _isbn, _book}), do: emit_resolution(:resolved)

  defp emit_resolution_outcome({:rejected, _candidate_id, reason}),
    do: emit_resolution(whitelist_resolution_reason(reason))

  defp emit_resolution(outcome) do
    :telemetry.execute([:stacks, :moderation, :isbn_resolution], %{count: 1}, %{outcome: outcome})
  end

  defp whitelist_resolution_reason(reason) when reason in @resolution_reasons, do: reason
  defp whitelist_resolution_reason(_), do: :other

  defp drop_excluded_isbn_candidates(candidates, []), do: candidates

  defp drop_excluded_isbn_candidates(candidates, excluded_isbns) do
    Enum.reject(candidates, fn candidate ->
      case Map.get(candidate, "potential_isbns") do
        [isbn | _] when is_binary(isbn) -> excluded_isbn?(isbn, excluded_isbns)
        _ -> false
      end
    end)
  end

  defp excluded_isbn?(isbn, excluded_isbns) do
    normalised = normalise_isbn(isbn)
    normalised != "" and Enum.any?(excluded_isbns, &(normalise_isbn(&1) == normalised))
  end

  defp normalise_isbn(value) when is_binary(value), do: ISBN.canonical_isbn13(value)

  defp normalise_isbn(_), do: ""

  defp resolve_and_store(candidate, idx, context) do
    case check_confidence(candidate, idx) do
      :ok -> do_resolve_and_store(candidate, idx, context)
      {:skip, reason} -> {:rejected, candidate_identifier(candidate), reason}
    end
  end

  defp do_resolve_and_store(candidate, idx, context) do
    case resolve_candidate(candidate, idx, context) do
      {:ok, isbn, metadata} ->
        store_if_corroborated(candidate, isbn, metadata, idx, context)

      {:error, reason} ->
        Logger.warning("Moderation: candidate #{idx} failed to resolve: #{inspect(reason)}")
        {:rejected, candidate_identifier(candidate), reason}
    end
  end

  # ⬛ COVER CORROBORATION GATE (flag-gated, default OFF). On a TITLE-resolved
  # candidate, confirm with the VLM that the uploaded photo is the SAME BOOK as
  # the resolved cover before storing — rejecting a non-book object (board game,
  # box, journal) whose printed text coincidentally matched a real book title
  # (the `book_adjacent` false-positive class). The VLM judges by title/author
  # read off the covers, so it is robust to edition art and to a back-cover photo.
  #
  # ⚖️ FAIL-OPEN, DELIBERATELY. A cover fetch or compare error returns `:ok`,
  # never a reject — an infra fault must not cost a reader a real identification.
  # Barcode-resolved candidates (self-verifying ISBN) skip it entirely.
  defp store_if_corroborated(candidate, isbn, metadata, idx, context) do
    case cover_verdict(candidate, isbn, metadata, idx, context) do
      {:reject, reason} ->
        Logger.info(
          "Moderation: candidate #{idx} ISBN #{isbn} rejected by cover corroboration (#{reason})"
        )

        {:rejected, isbn, reason}

      {:store, store_isbn, store_metadata} ->
        if store_isbn != isbn do
          Logger.info(
            "Moderation: candidate #{idx} cover-selected #{store_isbn} over ranked winner #{isbn}"
          )
        end

        case store_book(store_isbn, store_metadata, context) do
          {:ok, book} ->
            {:resolved, store_isbn, book}

          {:error, reason} ->
            Logger.warning(
              "Moderation: candidate #{idx} ISBN #{store_isbn} failed to store: #{inspect(reason)}"
            )

            {:rejected, store_isbn, store_failure_reason(reason)}
        end
    end
  end

  defp cover_verdict(candidate, isbn, metadata, idx, context) do
    cond do
      context[:image_b64] in [nil, ""] ->
        Logger.info(
          "Moderation: cover gates skipped for candidate #{idx} — no photo bytes in context"
        )

        {:store, isbn, metadata}

      # A rescue candidate is a TRANSCRIPTION CLAIM with no barcode behind it:
      # it corroborates whenever a photo exists, independent of the
      # corroboration flag, or the rescue would trust its own guesses.
      rescue_candidate?(candidate) ->
        case compare_photo_result(isbn, metadata, context) do
          :different -> {:reject, :cover_mismatch}
          _ -> {:store, isbn, metadata}
        end

      not cover_corroboration_enabled?() ->
        {:store, isbn, metadata}

      candidate_isbn(candidate) != nil ->
        {:store, isbn, metadata}

      true ->
        corroborated_verdict(candidate, isbn, metadata, idx, context)
    end
  end

  defp corroborated_verdict(candidate, isbn, metadata, idx, context) do
    result = compare_photo_result(isbn, metadata, context)
    Logger.info("Moderation: cover corroboration isbn=#{isbn} verdict=#{result}")

    case result do
      :same ->
        {:store, isbn, metadata}

      # Fail open on infra faults, exactly as corroboration always has.
      :error ->
        {:store, isbn, metadata}

      :no_cover ->
        select_alternative(candidate, idx, context, [isbn], {:store, isbn, metadata})

      :different ->
        select_alternative(candidate, idx, context, [isbn], {:reject, :cover_mismatch})
    end
  end

  # COVER-SELECT (`COVER_SELECT`, default OFF): when the photo shows exactly ONE
  # book and the title-search winner cannot be cover-confirmed, ask the search
  # for its next candidates (the existing excluded-ISBN mechanism) and prefer
  # the first one whose cover the VLM confirms against the photo. A positive
  # confirmation may OVERRIDE the ranking — the measured case reads "Flyboys"
  # off a mirrored cover but hallucinates an author that positively matches a
  # COVERLESS stranger ("Farm Boy to Flyboy"), which the fail-open then keeps;
  # only the cover can arbitrate. Exhausting the alternates falls back to the
  # verdict corroboration alone would have given, so with the flag OFF, or on
  # multi-book images, behaviour is identical to corroboration.
  defp select_alternative(candidate, idx, context, seen, fallback) do
    if cover_select_enabled?() and Map.get(context, :candidate_count) == 1 do
      case try_alternates(candidate, idx, context, seen, fallback, 2) do
        ^fallback -> author_stripped_attempt(candidate, idx, context, seen, fallback)
        selected -> selected
      end
    else
      fallback
    end
  end

  # The measured failure needing this: the model reads the TITLE correctly off
  # a mirrored cover but HALLUCINATES the author, and the hallucinated name
  # steers every ranked candidate toward strangers (it positively matched
  # "Farm Boy to Flyboy — Darrel F. Smith", and the real Flyboys never
  # surfaced in winner + 2 alternates). One retry with the suspect author
  # STRIPPED lets the title speak alone — and it may only ever store a
  # COVER-CONFIRMED book, so a non-book photo still ends in the fallback.
  defp author_stripped_attempt(candidate, idx, context, seen, fallback) do
    stripped = candidate |> Map.put("author", nil) |> Map.delete("potential_isbns")

    if is_binary(normalise_author(candidate["author"])) do
      # The stripped walk gets its own small budget: the first title-only hit
      # was the right WORK's coverless audio edition, one seat ahead of the
      # confirmable print edition.
      case try_alternates(stripped, idx, context, seen, :__no_confirmed_edition__, 3) do
        :__no_confirmed_edition__ -> fallback
        selected -> selected
      end
    else
      fallback
    end
  end

  defp try_alternates(_candidate, _idx, _context, _seen, fallback, 0), do: fallback

  defp try_alternates(candidate, idx, context, seen, fallback, budget) do
    ctx = Map.update(context, :excluded_isbns, seen, &(seen ++ &1))

    case resolve_candidate(Map.delete(candidate, "potential_isbns"), idx, ctx) do
      {:ok, alt_isbn, alt_meta} ->
        case compare_photo_result(alt_isbn, alt_meta, context) do
          :same -> {:store, alt_isbn, alt_meta}
          _ -> try_alternates(candidate, idx, context, [alt_isbn | seen], fallback, budget - 1)
        end

      _ ->
        fallback
    end
  end

  defp cover_select_enabled? do
    Application.get_env(:core, :cover_select, System.get_env("COVER_SELECT") != "0")
  end

  # The cover to corroborate against: the resolver's own `cover_image_url` when it
  # carried one, else a by-ISBN resolve of the resolved ISBN. The objects
  # text-resolve to obscure catalogue stubs whose TITLE-search metadata has no
  # cover; `ISBNResolver.resolve/1` races Google Books + Open Library by ISBN
  # (cached, fused) and returns the cover when either catalogue has one — which
  # is what gives the gate a cover to judge. When neither does, there is no
  # cover anywhere and corroboration fails open rather than guessing.
  defp cover_urls_for(isbn, metadata) do
    # ⚖️ MULTI-SOURCE, because the single GB source self-disabled the whole
    # cover machinery in any environment where Google Books is unreachable
    # (quota, Fly-egress filtering, a blown fuse): no URL meant :no_cover and
    # a failed FETCH meant :error → fail-open → the select walk never ran.
    # covers.openlibrary.org is keyless, ISBN-addressed, and 404s on a
    # missing cover (`default=false`), so it stays a truthful source.
    [
      metadata_cover(metadata),
      resolved_cover(isbn),
      "https://covers.openlibrary.org/b/isbn/#{isbn}-L.jpg?default=false"
    ]
    |> Enum.filter(& &1)
    |> Enum.uniq()
  end

  defp metadata_cover(metadata) when is_map(metadata),
    do: present(metadata[:cover_image_url]) || present(metadata["cover_image_url"])

  defp metadata_cover(_), do: nil

  defp resolved_cover(isbn), do: present(ISBNResolver.cover_by_isbn(isbn))

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil

  defp compare_photo_result(isbn, metadata, context) do
    compare_photo_via(cover_urls_for(isbn, metadata), context)
  rescue
    # Defence-in-depth: a cover fault must NEVER crash the hard gate or reject
    # a real book. Any raise reads as an infra error, which fails open.
    e ->
      Logger.warning("Moderation: cover compare FAIL-OPEN via raise: #{Exception.message(e)}")
      :error
  end

  # Fail-open is the right verdict and the WRONG silence: a preview ran the
  # whole E2E suite with every compare dying invisibly, and nothing in any
  # log said which leg. Each leg logs its own failure (host only — never the
  # full URL, never image bytes).
  #
  # ⚖️ A failed cover FETCH is "try the next source", and exhausting the
  # sources is :no_cover — NOT :error. :error fails open (store unexamined),
  # which turned one dead catalogue into the select walk never running;
  # :no_cover is what hands the single-book case to the walk, where the
  # alternates get their own covers from the surviving sources. :error is
  # reserved for the VLM call itself failing, where a wrong fail-closed
  # verdict could reject a real book.
  defp compare_photo_via([], _context), do: :no_cover

  defp compare_photo_via([url | rest], context) do
    case fetch_cover_b64(url) do
      {:ok, cover_b64} ->
        vlm_compare(cover_b64, context)

      other ->
        Logger.info(
          "Moderation: cover fetch failed host=#{URI.parse(url).host} " <>
            "(#{inspect(other)}) — trying the next source (#{length(rest)} left)"
        )

        compare_photo_via(rest, context)
    end
  end

  # ⛔ THE COMPARE CARRIES ITS OWN BUDGET, OR ONE WEDGED CALL EATS THE BOOK.
  # The vision client's ceiling (AIClient.receive_timeout_ms/0, ~330s) is sized
  # for a cold-start /analyze, and the candidate task's kill in the resolver
  # fan-out fires at that SAME ceiling — so a hung /compare never reached the
  # fail-open clause below: the task was killed first and a correctly-resolved
  # book was dropped as :task_exit (observed live: the mixed_text eval fixture
  # resolved all five candidates and lost one to a single 330s compare hang).
  # A warm compare answers in 2–10s; at 30s the hang reads as the infra fault
  # it is and fails open like every other cover fault — the book stores
  # unexamined instead of vanishing.
  @compare_budget_ms 30_000

  @doc false
  def compare_budget_ms do
    Application.get_env(:core, :moderation_compare_budget_ms, @compare_budget_ms)
  end

  defp vlm_compare(cover_b64, context) do
    photo_b64 = context[:image_b64]

    task =
      Task.async(fn ->
        try do
          AIClient.compare_covers(photo_b64, cover_b64)
        rescue
          e -> {:error, e}
        end
      end)

    case Task.yield(task, compare_budget_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, true}} -> :same
      {:ok, {:ok, false}} -> :different
      {:ok, other} -> log_fail_open("VLM compare", other)
      {:exit, reason} -> log_fail_open("VLM compare", {:exit, reason})
      nil -> log_fail_open("VLM compare", :compare_budget_exceeded)
    end
  end

  # Only the VLM leg fails OPEN now — a failed cover fetch tries the next
  # source and exhaustion is :no_cover (see compare_photo_via), so this
  # logger lost its url parameter along with its other caller.
  defp log_fail_open(leg, reason) do
    Logger.warning("Moderation: cover compare FAIL-OPEN at #{leg}: #{inspect(reason)}")
    :error
  end

  # ⚖️ THE PRODUCTION PIPELINE CARRIES A URL, NOT BYTES. The worker hands
  # moderation a presigned `image_url` (`image_b64` is the legacy path the
  # evals drive), while every cover compare below consumes bytes from
  # `context[:image_b64]` — so without this fetch the photo-less branch of
  # `cover_verdict` stored every URL-path candidate unexamined, and the gates
  # only ever ran where the evals proved them. One fetch here, before the
  # candidate fan-out, serves every candidate task and every leg of the
  # select walk. Skipped when no candidate can reach a compare (all carry
  # their own ISBN and none is a rescue claim). Logs the host only: a
  # presigned URL embeds its authorization in the query string.
  defp hydrate_photo(context, candidates) do
    cond do
      present(context[:image_b64]) ->
        context

      is_nil(present(context[:image_url])) ->
        context

      Enum.all?(candidates, &(candidate_isbn(&1) != nil and not rescue_candidate?(&1))) ->
        context

      true ->
        url = context[:image_url]

        case fetch_cover_b64(url) do
          {:ok, photo_b64} ->
            Map.put(context, :image_b64, photo_b64)

          other ->
            Logger.info(
              "Moderation: photo fetch for the cover gates failed host=#{URI.parse(url).host} " <>
                "(#{inspect(other)}) — gates fall open"
            )

            context
        end
    end
  end

  defp fetch_cover_b64(url), do: cover_fetcher().fetch_b64(url)

  # Seam (see `:isbn_http_client`): the cover-byte fetch is an outbound transport,
  # so a test must be able to swap it. Default is the live fetcher; test config
  # points it at a no-network mock.
  defp cover_fetcher, do: Application.get_env(:core, :cover_fetcher, Stacks.Books.CoverFetcher)

  # ⚖️ ON BY DEFAULT. These gates are how the shipped system is meant to
  # behave, so the code defaults to them and an explicit value opts OUT
  # (env "0", or app config false — the test roster does the latter). The
  # first design delivered "1" through fly secrets, and one undeliverable
  # flag silently reverted the preview to ungated behaviour.
  defp cover_corroboration_enabled? do
    Application.get_env(
      :core,
      :cover_corroboration,
      System.get_env("COVER_CORROBORATION") != "0"
    )
  end

  defp check_confidence(candidate, idx) do
    case candidate_confidence(candidate) do
      nil ->
        :ok

      confidence when is_number(confidence) ->
        threshold = enrichment_confidence_threshold()

        if confidence < threshold do
          isbn = candidate_isbn(candidate)

          :telemetry.execute(
            [:stacks, :enrichment, :candidate, :skipped],
            %{count: 1, confidence: confidence},
            %{isbn: isbn, reason: :low_confidence, threshold: threshold}
          )

          Logger.info(
            "Moderation: candidate #{idx} skipped — confidence #{confidence} below threshold #{threshold}"
          )

          {:skip, :low_confidence}
        else
          :ok
        end
    end
  end

  defp candidate_confidence(%{"confidence" => confidence}), do: confidence
  defp candidate_confidence(_), do: nil

  defp candidate_isbn(%{"potential_isbns" => [isbn | _]})
       when is_binary(isbn) and isbn != "",
       do: isbn

  defp candidate_isbn(_), do: nil

  defp enrichment_confidence_threshold do
    Application.get_env(:core, :enrichment_confidence_threshold, 0.5)
  end

  defp candidate_identifier(%{"potential_isbns" => [isbn | _]})
       when is_binary(isbn) and isbn != "",
       do: isbn

  defp candidate_identifier(%{"title" => title}) when is_binary(title) and title != "", do: title
  defp candidate_identifier(_), do: "unknown"

  defp store_failure_reason(%Ecto.Changeset{}), do: :invalid_book
  defp store_failure_reason(reason) when is_atom(reason), do: reason
  defp store_failure_reason(_), do: :store_failed

  # ⛔ CANONICALISED AND CHECK-DIGIT VALIDATED AT THE SEAM, because this is
  # where a MODEL-READ ISBN enters the system. The extract prompt now asks the
  # VLM to read the digits printed beside a barcode — those survive glare,
  # curvature and a covering thumb where the bar pattern pyzbar needs does
  # not — and a model that reads digits can misread them.
  #
  # ⚖️ `canonical_isbn13/1` returns nil for anything whose check digit does
  # not hold, so a misread falls through to the title search below rather than
  # resolving as a different book. That is the whole safety argument for
  # asking a generative model for an identifier at all: the checksum is a
  # verifier the model does not control. A 10-digit ISBN converts here too,
  # which is what `normalise_edition_isbn10` had to correct retroactively.
  defp resolve_candidate(%{"potential_isbns" => [isbn | _]} = candidate, idx, context)
       when is_binary(isbn) and isbn != "" do
    # ⚠️ TWO FUNCTIONS, TWO JOBS, AND THEY ARE NOT INTERCHANGEABLE.
    # `canonical_isbn13/1` is a COMPARISON normaliser — its own doc says
    # "anything else returns stripped/upcased unchanged", so a checksum-invalid
    # ISBN-13 passes straight through it. Using it alone here looked like
    # validation and was not: a test asserting the misread never reached the
    # resolver failed on the first run that could actually tell.
    #
    # ⬛ `valid_isbn_checksum?/1` is the validator, and its doc already names
    # this caller: "publicly exposed so callers (e.g. Stacks.Moderation) can
    # trust a scanner-decoded ISBN without a round-trip to Open Library".
    # Validate first, canonicalise second.
    stripped = String.replace(isbn, ~r/[\s-]/, "")

    case ISBN.valid_isbn_checksum?(stripped) and ISBN.canonical_isbn13(stripped) do
      false ->
        Logger.info(
          "Moderation: candidate #{idx} offered ISBN #{inspect(isbn)} that fails its own " <>
            "check digit — falling through to title search rather than trusting it"
        )

        resolve_candidate(Map.delete(candidate, "potential_isbns"), idx, context)

      canonical ->
        # ⛔ CROSS-CHECK THE ISBN AGAINST THE TITLE THE MODEL READ, because a
        # well-formed hallucination defeats every other guard here. The prompt
        # template briefly carried a real ISBN as an example and the model
        # copied it onto 10 of 16 unrelated books — a value whose check digit
        # holds and which resolves against Open Library, so both the checksum
        # and the ISBN hard gate passed it. A reader photographing one book
        # would have been given another.
        #
        # ⚖️ The two readings are independent: the digits come off the barcode
        # area, the title off the cover. Agreement is weak evidence; DISAGREEMENT
        # is strong evidence that one of them is invented. Preferring the title
        # search on disagreement costs a cheap lookup and converts a silently
        # wrong identification into a correct one or none.
        case cross_check_isbn_title(canonical, candidate, idx) do
          :ok ->
            Logger.info("Moderation: candidate #{idx} has direct ISBN #{canonical}")
            {:ok, canonical, nil}

          :disagrees ->
            resolve_candidate(Map.delete(candidate, "potential_isbns"), idx, context)
        end
    end
  end

  defp resolve_candidate(candidate, idx, context) do
    title = normalise_nullish_text(candidate["title"])
    author = normalise_author(candidate["author"])
    raw_text = normalise_nullish_text(candidate["raw_text"])
    excluded_isbns = Map.get(context, :excluded_isbns, [])
    excluded_descriptors = Map.get(context, :excluded_books, [])

    Logger.info(
      "Moderation: candidate #{idx} has no ISBN, searching (title=#{inspect(title)}, " <>
        "author=#{inspect(author)}, raw_text=#{ocr_shape(raw_text)})"
    )

    case title_fallback(title, author, raw_text, excluded_isbns, excluded_descriptors) do
      {:ok, isbn, metadata} ->
        maybe_surname_retry(
          {title, author, raw_text, excluded_isbns, excluded_descriptors},
          isbn,
          metadata
        )

      error ->
        error
    end
  end

  # A full author string the CATALOGUE cannot match silently degrades the
  # search to title-only, where generic titles are flooded by the famous
  # homonym: "The Idiot" read with author "Eliot B. Batuman" came back as
  # Dostoevsky's "Idioten" because Open Library's author filter had zero rows
  # for the full string and Elif Batuman's book never entered the ranking.
  # When the winner's author shares NO token with the one the cover read,
  # retry ONCE with the surname alone — and prefer that winner only when it
  # actually carries the surname, so a true no-match keeps today's result.
  defp maybe_surname_retry({title, author, raw_text, excluded, descriptors}, isbn, metadata) do
    with a when is_binary(a) <- author,
         false <- authors_share_token?(a, resolved_author(metadata)),
         surname when is_binary(surname) and surname != a <- author_surname(a),
         {:ok, isbn2, meta2} <- title_fallback(title, surname, raw_text, excluded, descriptors),
         true <- authors_share_token?(surname, resolved_author(meta2)),
         # ⛔ The retry winner must ALSO agree on the TITLE. The author-only
         # search rides the scorer's author-match waiver past the title floor,
         # so without this line a surname-sharing DIFFERENT work replaces a
         # right-work winner — observed live: "The Idiot — Elif Batuman"
         # retried into her "Either/Or" on the preview, three runs straight.
         true <- titles_agree?(title, resolved_title(meta2)) do
      Logger.info(
        "Moderation: surname retry preferred #{isbn2} (#{inspect(resolved_author(meta2))}) " <>
          "over #{isbn} (#{inspect(resolved_author(metadata))}) for author #{inspect(a)}"
      )

      {:ok, isbn2, meta2}
    else
      _ -> {:ok, isbn, metadata}
    end
  end

  defp resolved_author(metadata) when is_map(metadata),
    do: metadata[:author] || metadata["author"]

  defp resolved_title(metadata) when is_map(metadata),
    do: metadata[:title] || metadata["title"]

  defp authors_share_token?(a, b) when is_binary(a) and is_binary(b) do
    ta = author_tokens(a)
    tb = author_tokens(b)
    ta != [] and tb != [] and not MapSet.disjoint?(MapSet.new(ta), MapSet.new(tb))
  end

  defp authors_share_token?(_, _), do: false

  defp author_tokens(name) do
    name
    |> String.downcase()
    |> String.split(~r/[^a-z]+/, trim: true)
    |> Enum.filter(&(String.length(&1) >= 3))
  end

  defp author_surname(author) do
    case author_tokens(author) do
      [] -> nil
      tokens -> List.last(tokens)
    end
  end

  @nullish_author_values ["null", "none", "n/a", "unknown", ""]

  # ⚠️ Absent evidence is NOT disagreement. When the model read no title, or
  # the resolver returns no title for the ISBN, there is nothing to compare and
  # the ISBN stands on its checksum alone — the behaviour before this check
  # existed. Treating "cannot tell" as "disagrees" would reject the barcode
  # tier's own answers, which carry no title at all.
  defp cross_check_isbn_title(isbn, candidate, idx) do
    read_title = normalise_nullish_text(candidate["title"])

    with true <- is_binary(read_title) and read_title != "",
         {:ok, resolved} <- ISBNResolver.resolve(isbn),
         # ⚠️ ATOM key. `build_open_library_metadata/1` returns %{title: ...},
         # not a string-keyed map — reading "title" here silently matched
         # nothing and the cross-check passed everything.
         resolved_title when is_binary(resolved_title) <- Map.get(resolved, :title) do
      if titles_agree?(read_title, resolved_title) do
        :ok
      else
        Logger.warning(
          "Moderation: candidate #{idx} offered ISBN #{isbn}, which resolves to " <>
            "#{inspect(resolved_title)} while the cover reads #{inspect(read_title)} — " <>
            "treating the ISBN as unread and searching on the title instead"
        )

        :disagrees
      end
    else
      _ -> :ok
    end
  end

  # ⬛ Containment on normalised text, matching how the eval scores a title: a
  # cover prints "Flyboys: A True Story of Courage" where the catalogue holds
  # "Flyboys". Equality would reject almost every correct pair.
  defp titles_agree?(a, b) do
    na = normalise_title_for_match(a)
    nb = normalise_title_for_match(b)
    na != "" and nb != "" and (String.contains?(na, nb) or String.contains?(nb, na))
  end

  defp normalise_title_for_match(s) do
    s
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, " ")
    |> String.trim()
  end

  defp normalise_author(value) when is_binary(value) do
    if String.downcase(String.trim(value)) in @nullish_author_values, do: nil, else: value
  end

  defp normalise_author(_), do: nil

  defp normalise_nullish_text(value) when is_binary(value) do
    if String.downcase(String.trim(value)) == "null", do: nil, else: value
  end

  defp normalise_nullish_text(_), do: nil

  # Bag-of-words: no title line was picked out, but the engine read words.
  # The resolver builds keyword queries from `raw_text` alone; the scorer's
  # plausibility floor and the ISBN hard gate still decide acceptance.
  defp title_fallback(title, author, raw_text, excluded_isbns, excluded_descriptors)
       when (is_nil(title) or title == "") and is_binary(raw_text) and raw_text != "" do
    do_title_search(nil, author, raw_text, excluded_isbns, excluded_descriptors)
  end

  defp title_fallback(nil, _author, _raw_text, _excluded_isbns, _excluded_descriptors),
    do: {:error, :isbn_not_found}

  defp title_fallback("", _author, _raw_text, _excluded_isbns, _excluded_descriptors),
    do: {:error, :isbn_not_found}

  defp title_fallback(title, author, raw_text, excluded_isbns, excluded_descriptors),
    do: do_title_search(title, author, raw_text, excluded_isbns, excluded_descriptors)

  defp do_title_search(title, author, raw_text, excluded_isbns, excluded_descriptors) do
    case ISBNResolver.search_by_title(title, author, raw_text,
           excluded_isbns: excluded_isbns,
           excluded_book_descriptors: excluded_descriptors
         ) do
      {:ok, isbn, metadata} ->
        Logger.info("Moderation: title search found ISBN #{isbn} for #{inspect(title)}")
        {:ok, isbn, metadata}

      {:error, :not_found} ->
        Logger.warning("Moderation: title search found no results for #{inspect(title)}")
        {:error, :isbn_not_found}

      {:error, :unavailable} ->
        Logger.warning(
          "Moderation: title search for '#{title}' could not be completed — " <>
            "OL/GB unavailable, not recording an absence"
        )

        {:error, :resolver_unavailable}
    end
  end

  defp store_book(isbn, prefetched_metadata, context) do
    Stacks.Telemetry.phase(
      :persistence,
      %{upload_id: Map.get(context, :image_id), isbn: isbn},
      fn ->
        isbn
        |> resolve_metadata(prefetched_metadata, context)
        |> persist(isbn, context)
      end
    )
  end

  defp persist({:ok, metadata, used_fast_path}, isbn, context) do
    case Books.find_existing(isbn) do
      nil -> Books.create(build_book_attrs(isbn, metadata, used_fast_path, context))
      existing -> {:ok, existing}
    end
  end

  defp persist({:error, :resolver_unavailable}, isbn, _context) do
    case Books.find_existing(isbn) do
      nil -> {:error, :resolver_unavailable}
      existing -> {:ok, existing}
    end
  end

  defp resolve_metadata(_isbn, prefetched_metadata, _context)
       when not is_nil(prefetched_metadata) do
    {:ok, prefetched_metadata, false}
  end

  defp resolve_metadata(isbn, _prefetched_metadata, context) do
    if fast_path?(isbn, context) do
      enqueue_metadata_enrichment(isbn)
      {:ok, %{}, true}
    else
      case Books.resolve_isbn(isbn) do
        {:ok, data} -> {:ok, data, false}
        {:error, reason} -> resolver_outcome(reason)
      end
    end
  end

  defp resolver_outcome(reason) do
    if ISBNResolver.resolver_error?(reason) do
      case ISBNResolver.determination(reason) do
        :not_found -> {:ok, %{}, false}
        :unavailable -> {:error, :resolver_unavailable}
      end
    else
      Logger.warning(
        "Moderation: ISBN resolver returned #{inspect(reason)}, which is outside " <>
          "ISBNResolver.error_reason/0 — treating as unavailable"
      )

      {:error, :resolver_unavailable}
    end
  end

  defp fast_path?(isbn, context) do
    context[:vision_model_used] == "local_ocr" and ISBN.valid_isbn_checksum?(isbn)
  end

  defp build_book_attrs(isbn, metadata, used_fast_path, context) do
    base_attrs = %{
      "isbn" => isbn,
      "title" => derive_title(isbn, metadata, used_fast_path),
      "open_library_id" => metadata[:open_library_id],
      "google_books_id" => metadata[:google_books_id],
      "verification_source" => if(used_fast_path, do: "barcode_unverified"),
      "subjects" => metadata[:subjects] || [],
      "bisac_codes" => metadata[:bisac_codes] || [],
      "description" => metadata[:description],
      "cover_image_url" => metadata[:cover_image_url],
      "publisher" => metadata[:publisher],
      "publication_year" => metadata[:publication_year],
      "page_count" => metadata[:page_count],
      "author" => metadata[:author]
    }

    Map.merge(base_attrs, context[:book_attrs] || %{})
  end

  defp derive_title(isbn, metadata, used_fast_path) do
    cond do
      metadata[:title] -> metadata[:title]
      used_fast_path -> "ISBN #{isbn}"
      true -> nil
    end
  end

  defp enqueue_metadata_enrichment(isbn) do
    case %{"isbn" => isbn}
         |> EnrichBookJob.new()
         |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Moderation: failed to enqueue EnrichBookMetadataJob for #{isbn}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "Moderation: EnrichBookMetadataJob enqueue raised for #{isbn}: #{inspect(exception)}"
      )

      :ok
  end

  # A SHAPE, never the text. `raw_text` is the vision model's raw OCR of a region
  # of a user's uploaded photograph, and this line used to `inspect/1` it whole
  # at :info.
  #
  # The architecture doc names the risk this realises in terms — a reader
  # photographing a bookshelf may capture other people who never consented to
  # being processed by a vision model, and whatever text is in frame with them —
  # and its stated mitigation, that the service returns no raw OCR, was never
  # true: `raw_text` is a declared proto field populated from the model.
  #
  # ⚠️ Deliberately NOT a redactor. An off-the-shelf PII redactor detects named
  # entities and emits everything it does not classify, which on arbitrary OCR
  # means most of the text still reaches the log and the failure mode is a
  # confident miss. What the diagnostic actually needs is "was there text, how
  # much, and did it contain anything ISBN-shaped" — which is a summary, not a
  # redaction, and is deterministic rather than probabilistic.
  #
  # The exposure was logs only: `raw_text` is in-memory, with no Ecto schema,
  # dbt model or `persisted.exs` entry, so erasure never had anything to reach.
  #
  # Only `nil | binary()` can arrive: the sole caller passes the result of
  # `normalise_nullish_text/1`, whose catch-all collapses every other term to
  # `nil`. A fourth defensive clause here looked like belt-and-braces and was
  # the opposite — dialyzer proved it unreachable, and had anything reached it,
  # `other.__struct__` would have raised on any non-struct, turning a log line
  # into an exception inside the caller. The narrowing belongs upstream, where
  # it already is.
  defp ocr_shape(nil), do: "none"
  defp ocr_shape(""), do: "empty"

  defp ocr_shape(text) when is_binary(text) do
    digit_runs = Regex.scan(~r/\d{10}|\d{13}/, text) |> length()
    "#{byte_size(text)}B/#{digit_runs}isbn-shaped"
  end
end
