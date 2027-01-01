defmodule Mix.Tasks.Eval.Assistant do
  @shortdoc "Scores the writing assistant against the golden set, gating on per-dimension no-regression"

  @moduledoc """
      Runs the golden set through the per-dimension scorers and gates on
      no-regression against the recorded baseline.

          mix eval.assistant            # score, compare to the baseline, gate
          mix eval.assistant --record   # write this run's score as the new baseline

      Mirrors `mix eval.vision`: the gate is PER DIMENSION (never a blended
      total, so a model cannot trade faithfulness for fluency and average its way
      through), the baseline is MODEL-STAMPED (a run under a different model is a
      mismatch, not a comparison), and the failure modes that turn a gate into
      decoration are refused — an empty golden set and a missing baseline both
      RAISE rather than report 0/0.

      While the golden set is the dummy placeholder set, responses are canned and
      the model stamp is `canned`; the recorded baseline inherits
      `placeholder: true`, and `scripts/check-assistant-promoted.sh` refuses
      merge/promotion until the owner's real set flips it to false. The real eval
      runs the live assistant pipeline (retrieval + the dialogue model) on a
      deployment; this task scores whatever response each turn carries.
  """
  use Mix.Task

  alias Stacks.AI.{ModalDialogueClient, ModalLLMClient, TogetherClient}
  alias Stacks.WritingAssistant.{Assistant, GoldenEval}

  @golden_path "priv/eval/assistant_golden.exs"
  @baseline_path "priv/eval/assistant_baseline.json"

  @impl Mix.Task
  def run(argv) do
    # Start the app FIRST (as `eval.vision` does): this loads config/runtime.exs —
    # which routes `:assistant_judge_client` to the Modal judge when LLM_SERVICE_URL
    # is set — and starts the Repo the budget check reads. Without it, --live runs
    # against the compile-time Together default with no Repo, which is the exact
    # pair of failures the first deploy showed.
    Mix.Task.run("app.start")
    configure_modal_from_env()

    {opts, _, _} =
      OptionParser.parse(argv, strict: [record: :boolean, judge: :boolean, live: :boolean])

    golden = load_golden()

    if golden.turns == [] do
      Mix.raise(
        "empty golden set: a run over nothing scores 0/0 and reports no regression, " <>
          "which is a gate passing because it tested nothing."
      )
    end

    live? = opts[:live] || false
    judge? = opts[:judge] || false
    assert_live_judged_if_required(opts[:record] || false, live?, judge?)

    # --live regenerates each turn's response through the REAL pipeline (retrieval
    # + the dialogue model), so the eval measures what the deployed assistant
    # actually says — not a response captured once and frozen. This is what closes
    # the blind spot: the stored-response scorers can only ever judge a generator
    # handed correct grounding, never whether the live path fetched any.
    if live?, do: warm_model(:dialogue)
    turns = if live?, do: regenerate(golden.turns), else: golden.turns
    model = model_stamp(golden, live?)

    if judge?, do: warm_model(:judge)
    results = GoldenEval.score(turns, judge: judge?)
    report(results, model)

    if opts[:record], do: record(results, model, golden.placeholder), else: gate(results, model)
  end

  # The dialogue + LLM routing in config/runtime.exs is gated on PHX_SERVER (the
  # running release), which a mix task does NOT set — so a --live/--judge run
  # would otherwise fall back to the dead Together default for both the dialogue
  # regeneration and the judge. Apply the same routing here, from the env vars the
  # deploy passes. A local/CI run sets none of these, so it keeps the test mocks.
  defp configure_modal_from_env do
    if url = System.get_env("DIALOGUE_SERVICE_URL") do
      Application.put_env(:core, :dialogue_service_url, url)
      Application.put_env(:core, :dialogue_client, Stacks.AI.ModalDialogueClient)
    end

    if url = System.get_env("LLM_SERVICE_URL") do
      Application.put_env(:core, :llm_service_url, url)
      Application.put_env(:core, :assistant_judge_client, Stacks.AI.ModalLLMClient)

      Application.put_env(
        :core,
        :together_model,
        System.get_env("LLM_MODEL", "Qwen/Qwen2.5-32B-Instruct")
      )
    end
  end

  # Warm a GPU model to readiness BEFORE it is used to score. The 32B judge cold-
  # starts in minutes, and ModalLLMClient has no warm/retry of its own (it assumes
  # an Oban caller whose retries ride the cold start). The eval calls it
  # synchronously, so a judge call that lands mid-cold-start returns a transport
  # error — which Judge FAILS CLOSED and scores as FAIL. That is a transport failure
  # masquerading as a content verdict: it craters exactly the judged dimensions and
  # makes the run non-reproducible (one run 18/22, the next 3/22, same inputs). Pay
  # the cold start ONCE here, with retry, so the measured run hits a hot model; a
  # model that never comes up RAISES, because a run scored against a cold model is
  # noise dressed as a score, not a measurement. Mocks need no warming, so this is a
  # no-op unless the Modal client is wired (a local/CI run skips it).
  defp warm_model(:judge) do
    client = Application.get_env(:core, :assistant_judge_client)

    if client == ModalLLMClient do
      Mix.shell().info("warming the judge (32B) to readiness before scoring...")
      warm_until_ready("judge", 24, fn -> client.complete("PASS", max_tokens: 1) end)
    end
  end

  defp warm_model(:dialogue) do
    if Application.get_env(:core, :dialogue_client) == ModalDialogueClient do
      Mix.shell().info("warming the dialogue model (8B) to readiness before regeneration...")
      ModalDialogueClient.warmup()

      warm_until_ready("dialogue", 24, fn ->
        Assistant.respond(Ecto.UUID.generate(), "ping", grounding: [])
      end)
    end
  end

  defp warm_until_ready(who, 0, _fun) do
    Mix.raise(
      "#{who} never became reachable after warming — a run scored against a cold " <>
        "#{who} fails closed on every call, which is noise, not a measurement."
    )
  end

  defp warm_until_ready(who, attempts, fun) do
    case fun.() do
      {:ok, _} ->
        Mix.shell().info("#{who} warm.")

      {:error, reason} ->
        Mix.shell().info("#{who} warming (#{inspect(reason)}); #{attempts - 1} retries left...")
        Process.sleep(15_000)
        warm_until_ready(who, attempts - 1, fun)
    end
  end

  defp load_golden do
    {golden, _} = Code.eval_file(Application.app_dir(:core, @golden_path))
    golden
  end

  # Run each golden scenario through the live assistant. The user id is ephemeral
  # (no corpus of its own), so the turn grounds on its `draft` + the public arm —
  # exactly the path a real author's chat takes. A turn that errors keeps a marked
  # response so the scorers fail it rather than silently dropping it.
  defp regenerate(turns), do: Enum.map(turns, &regenerate_turn/1)

  defp regenerate_turn(turn) do
    # The author's text the question is about: an explicit `draft` when the case
    # carries one, else the case's own chunks (which ARE the author's writing).
    draft = Map.get(turn, :draft) || Enum.join(Map.get(turn, :chunks, []), "\n\n")

    # FREEZE the grounding so the turn reproduces run to run — no live-search
    # variance. A case that grounds on external sources carries them in `:grounding`
    # (the one public-lookup case does); every other case grounds on the draft alone
    # (own-writing questions are answered FROM the draft). Retrieval frozen +
    # generation greedy ⇒ the run is deterministic. Faithfulness is then scored
    # against exactly that grounding: the frozen sources for a public turn, the draft
    # (the chunks) for an own-writing turn.
    grounding = Map.get(turn, :grounding, [])

    # Which arm the frozen sources stand for, so a frozen §4e craft turn is
    # reproduced and scored AS craft (framed + cited that way), not as public.
    # Absent → the pipeline's default (public) framing, as the §4c cases expect.
    case Assistant.respond(Ecto.UUID.generate(), turn.prompt,
           draft: draft,
           grounding: grounding,
           grounding_source: Map.get(turn, :source)
         ) do
      {:ok, result} ->
        scored = if grounding == [], do: turn.chunks, else: grounding
        %{turn | response: result.response, chunks: scored}

      {:error, reason} ->
        %{turn | response: "[[eval: respond failed: #{inspect(reason)}]]"}
    end
  end

  defp model_stamp(%{placeholder: true}, false), do: "canned"
  defp model_stamp(_golden, true), do: Assistant.dialogue_model()
  defp model_stamp(_golden, false), do: TogetherClient.model()

  defp report(results, model) do
    Mix.shell().info("eval.assistant (model=#{model})")

    for dimension <- Enum.sort(Map.keys(results)) do
      counts = results[dimension]
      Mix.shell().info("  #{dimension}: #{counts.passed}/#{counts.total}")
    end
  end

  defp record(results, model, placeholder) do
    body = GoldenEval.to_baseline(results, model, placeholder)

    File.write!(
      Application.app_dir(:core, @baseline_path),
      Jason.encode!(body, pretty: true) <> "\n"
    )

    Mix.shell().info("recorded baseline -> #{@baseline_path} (placeholder=#{placeholder})")
  end

  defp gate(results, model) do
    case File.read(Application.app_dir(:core, @baseline_path)) do
      {:error, _} ->
        raise_gate(gate_decision(results, :no_baseline, model), model)

      {:ok, raw} ->
        baseline = Jason.decode!(raw)
        raise_gate(gate_decision(results, baseline, model), model)
    end
  end

  @doc """
      The promotion verdict as a PURE decision, so the gate that decides whether
      a candidate may ship is testable without a live service — the lesson
      `eval.vision`'s own gate learned (`baseline_for/2` is public for the same
      reason). Given this run's per-dimension `results`, the recorded `baseline`
      (the decoded JSON map, or `:no_baseline` when none is on disk), and this
      run's model stamp, it returns:

        * `:ok` — meets-or-exceeds the baseline on every recorded dimension;
        * `{:regressed, dims}` — one or more dimensions fell below baseline;
        * `{:model_mismatch, recorded}` — the baseline was recorded under a
          different model, so the two numbers are not comparable;
        * `:no_baseline` — nothing to compare against, which is never a pass.

      Only `:ok` clears the gate; `run/1` raises on everything else.
  """
  @spec gate_decision(map(), map() | :no_baseline, String.t()) ::
          :ok | {:regressed, [atom()]} | {:model_mismatch, String.t() | nil} | :no_baseline
  def gate_decision(_results, :no_baseline, _model), do: :no_baseline

  def gate_decision(results, %{"model" => baseline_model} = baseline, model) do
    if baseline_model != model do
      {:model_mismatch, baseline_model}
    else
      GoldenEval.compare(results, baseline["dimensions"])
    end
  end

  defp raise_gate(:ok, _model), do: Mix.shell().info("no per-dimension regression.")

  defp raise_gate(:no_baseline, _model) do
    Mix.raise(
      "no baseline at #{@baseline_path}: nothing to compare against is not a pass. " <>
        "Run `mix eval.assistant --record` first."
    )
  end

  defp raise_gate({:regressed, dimensions}, _model) do
    Mix.raise(
      "per-dimension regression in: #{Enum.map_join(dimensions, ", ", &to_string/1)}. " <>
        "The gate refuses promotion."
    )
  end

  defp raise_gate({:model_mismatch, recorded}, model) do
    Mix.raise(
      "baseline model mismatch: recorded for #{inspect(recorded)}, this run is " <>
        "#{inspect(model)}. A run under a different model is not comparable — " <>
        "re-record after a model swap."
    )
  end

  defp required?, do: System.get_env("EVAL_ASSISTANT_REQUIRED") == "1"

  # The hard-gate switch, mirroring `eval.vision`'s EVAL_VISION_REQUIRED. A local
  # or CI run leaves it unset and scores whatever each turn carries (canned on the
  # placeholder set) WITHOUT the run masquerading as a passed promotion gate. A
  # promote/deploy sets it to "1", which turns a run that is NOT a real gate — a
  # report-only run that regenerates nothing live or does not judge — into a hard
  # failure, exactly as the vision gate turns an un-run eval into exit 1. A "the
  # eval ran" that scored frozen or canned responses is not a measurement of the
  # deployed assistant, so it must never clear the gate. (--record is exempt: it
  # is how the first baseline is laid down.)
  defp assert_live_judged_if_required(record?, live?, judge?) do
    if required?() and not record? and not (live? and judge?) do
      Mix.raise(
        "EVAL_ASSISTANT_REQUIRED=1 but this is not a live judged run (live=#{live?}, " <>
          "judge=#{judge?}). A promotion gate must score the DEPLOYED assistant through " <>
          "the real pipeline with the judge, not a frozen or canned response — run " <>
          "`mix eval.assistant --live --judge`. Refusing rather than passing a run that " <>
          "measured nothing the reader will see."
      )
    end
  end
end
