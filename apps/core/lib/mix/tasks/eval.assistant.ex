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

  alias Stacks.AI.TogetherClient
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

    # --live regenerates each turn's response through the REAL pipeline (retrieval
    # + the dialogue model), so the eval measures what the deployed assistant
    # actually says — not a response captured once and frozen. This is what closes
    # the blind spot: the stored-response scorers can only ever judge a generator
    # handed correct grounding, never whether the live path fetched any.
    turns = if live?, do: regenerate(golden.turns), else: golden.turns
    model = model_stamp(golden, live?)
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

  defp load_golden do
    {golden, _} = Code.eval_file(Application.app_dir(:core, @golden_path))
    golden
  end

  # Run each golden scenario through the live assistant. The user id is ephemeral
  # (no corpus of its own), so the turn grounds on its `draft` + the public arm —
  # exactly the path a real author's chat takes. A turn that errors keeps a marked
  # response so the scorers fail it rather than silently dropping it.
  defp regenerate(turns) do
    Enum.map(turns, fn turn ->
      # The author's text the question is about: an explicit `draft` when the case
      # carries one, else the case's own chunks — which ARE the author's writing —
      # joined into a draft. Without this an ephemeral eval user has nothing to
      # ground on and every "what is my thesis?" turn is correctly but uselessly
      # answered from generic public search.
      draft = Map.get(turn, :draft) || Enum.join(Map.get(turn, :chunks, []), "\n\n")

      case Assistant.respond(Ecto.UUID.generate(), turn.prompt, draft: draft) do
        {:ok, result} -> %{turn | response: result.response}
        {:error, reason} -> %{turn | response: "[[eval: respond failed: #{inspect(reason)}]]"}
      end
    end)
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
        Mix.raise(
          "no baseline at #{@baseline_path}: nothing to compare against is not a pass. " <>
            "Run `mix eval.assistant --record` first."
        )

      {:ok, raw} ->
        baseline = Jason.decode!(raw)
        check_model(baseline["model"], model)

        case GoldenEval.compare(results, baseline["dimensions"]) do
          :ok ->
            Mix.shell().info("no per-dimension regression.")

          {:regressed, dimensions} ->
            Mix.raise(
              "per-dimension regression in: #{Enum.map_join(dimensions, ", ", &to_string/1)}. " <>
                "The gate refuses promotion."
            )
        end
    end
  end

  defp check_model(baseline_model, model) when baseline_model != model do
    Mix.raise(
      "baseline model mismatch: recorded for #{inspect(baseline_model)}, this run is " <>
        "#{inspect(model)}. A run under a different model is not comparable — re-record " <>
        "after a model swap."
    )
  end

  defp check_model(_same, _same2), do: :ok
end
