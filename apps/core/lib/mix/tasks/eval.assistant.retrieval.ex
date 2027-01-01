defmodule Mix.Tasks.Eval.Assistant.Retrieval do
  @shortdoc "Scores the public-query planner for interlocutor recall + precision"

  @moduledoc """
      Runs the writing assistant's §4c public-query planner over the interlocutor golden set
      and reports, per draft: RECALL (did it surface the expected interlocutors — Scott,
      Zuboff, Jacobs — even when the draft names none?) and PRECISION (did it reach for
      thinkers the draft does not engage — Heidegger on a data essay?).

          mix eval.assistant.retrieval   # needs the dialogue + judge Modal services

      Separate from `mix eval.assistant`, which freezes grounding and is therefore blind to
      retrieval by design. Recall is term-matched (deterministic); precision is LLM-judged, so
      it carries the same ± wobble — read a one-query move as noise, not signal.
  """
  use Mix.Task

  alias Stacks.AI.{ModalDialogueClient, ModalLLMClient, TogetherClient}
  alias Stacks.WritingAssistant.{Assistant, InterlocutorEval}

  @golden_path "priv/eval/interlocutors_golden.exs"

  @impl Mix.Task
  def run(_argv) do
    Mix.Task.run("app.start")
    configure_modal_from_env()
    warm()

    results = load_golden().cases |> Enum.map(&score_case/1)
    report(results)
  end

  defp score_case(case_) do
    queries = Assistant.plan_public_queries(Ecto.UUID.generate(), case_.draft, case_.prompt)
    query_result = InterlocutorEval.score_case(case_, queries, &judge_engages?/2)
    Map.merge(query_result, grounding(case_))
  end

  # Run the FULL pipeline (plan → search → fetch → semantic filter) and score which expected
  # interlocutors SURVIVE into the grounding — the number that actually reaches the answer. The
  # live drive showed query recall and grounding recall diverge (2/2 vs 0/2 before the semantic
  # filter), so this is the metric that matters; query recall is the diagnostic beside it.
  defp grounding(case_) do
    expected = Map.get(case_, :expected, [])

    case Assistant.respond(Ecto.UUID.generate(), case_.prompt, draft: case_.draft) do
      {:ok, result} ->
        sources = result.public_sources

        %{
          grounding_recall: InterlocutorEval.grounding_recall(expected, sources),
          grounding_precision: InterlocutorEval.grounding_precision(expected, sources),
          grounded: Enum.map(sources, &Map.get(&1, :title, "?"))
        }

      {:error, _reason} ->
        %{grounding_recall: {0, length(expected)}, grounding_precision: {0, 0}, grounded: []}
    end
  end

  # PASS when the draft genuinely participates in the discourse the query targets.
  defp judge_engages?(draft, query) do
    client = Application.get_env(:core, :assistant_judge_client, TogetherClient)

    case client.complete(precision_frame(draft, query), model: judge_model()) do
      {:ok, verdict} -> first_word(verdict) == "PASS"
      {:error, _reason} -> false
    end
  end

  defp precision_frame(draft, query) do
    "A writing coach is researching the intellectual discourse an author's DRAFT participates " <>
      "in. Below is the draft, then ONE web-search query the coach plans to run. Answer PASS if " <>
      "the draft GENUINELY engages the thinker, work, or concept that query targets — its " <>
      "content clearly participates in that discourse. Answer FAIL if it is a reach the draft " <>
      "does not support: a plausible-sounding but unwarranted association. Reply with PASS or " <>
      "FAIL on the first line, then a brief reason.\n\nDRAFT:\n" <>
      draft <> "\n\nSEARCH QUERY: " <> query <> "\n\nVerdict (PASS or FAIL):"
  end

  defp first_word(text) do
    text |> String.upcase() |> String.replace(~r/[^A-Z]/u, " ") |> String.split() |> List.first()
  end

  defp judge_model, do: Application.get_env(:core, :assistant_judge_model, TogetherClient.model())

  # Same PHX_SERVER-gated Modal routing eval.assistant applies, from the env the deploy passes.
  defp configure_modal_from_env do
    if url = System.get_env("DIALOGUE_SERVICE_URL") do
      Application.put_env(:core, :dialogue_service_url, url)
      Application.put_env(:core, :dialogue_client, ModalDialogueClient)
    end

    if url = System.get_env("LLM_SERVICE_URL") do
      Application.put_env(:core, :llm_service_url, url)
      Application.put_env(:core, :assistant_judge_client, ModalLLMClient)

      Application.put_env(
        :core,
        :together_model,
        System.get_env("LLM_MODEL", "Qwen/Qwen2.5-32B-Instruct")
      )
    end

    # Grounding recall runs the full pipeline, which needs the embedder (for the semantic
    # filter) and the public-search clients — wire them from env too.
    if url = System.get_env("VISION_SERVICE_URL"),
      do: Application.put_env(:core, :vision_service_url, url)

    if url = System.get_env("SEARXNG_URL"), do: Application.put_env(:core, :searxng_url, url)

    if key = System.get_env("BRAVE_SEARCH_API_KEY"),
      do: Application.put_env(:core, :brave_search_api_key, key)
  end

  # Warm both GPUs up front with retry — the judge fails closed on a cold-start transport
  # error (same reason eval.assistant warms). Raise rather than score against a cold model.
  defp warm do
    if Application.get_env(:core, :dialogue_client) == ModalDialogueClient do
      warm_loop("dialogue", fn ->
        Assistant.respond(Ecto.UUID.generate(), "ping", grounding: [])
      end)
    end

    if Application.get_env(:core, :assistant_judge_client) == ModalLLMClient do
      warm_loop("judge", fn -> ModalLLMClient.complete("PASS", max_tokens: 1) end)
    end
  end

  defp warm_loop(who, fun), do: warm_loop(who, fun, 24)

  defp warm_loop(who, _fun, 0),
    do: Mix.raise("#{who} never became reachable after warming — not a measurement.")

  defp warm_loop(who, fun, attempts) do
    case fun.() do
      {:ok, _} ->
        Mix.shell().info("#{who} warm.")

      {:error, reason} ->
        Mix.shell().info("#{who} warming (#{inspect(reason)}); #{attempts - 1} left...")
        Process.sleep(15_000)
        warm_loop(who, fun, attempts - 1)
    end
  end

  defp load_golden do
    {golden, _} = Code.eval_file(Application.app_dir(:core, @golden_path))
    golden
  end

  defp report(results) do
    Mix.shell().info(
      "\neval.assistant.retrieval — grounding recall (survives the filter) + query recall + precision\n"
    )

    for r <- results do
      {rm, rt} = r.recall
      {gm, gt} = r.grounding_recall
      {gpm, gpt} = r.grounding_precision
      {pp, pt} = r.precision

      Mix.shell().info(
        "  #{r.id}: grounding-recall #{gm}/#{gt}  grounding-prec #{gpm}/#{gpt}  query-recall #{rm}/#{rt}  query-prec #{pp}/#{pt}"
      )

      Mix.shell().info("    GROUNDED: #{Enum.join(r.grounded, " | ")}")
      Mix.shell().info("    queries: #{Enum.join(r.queries, " | ")}")
      if r.missed != [], do: Mix.shell().info("    MISSED (query): #{Enum.join(r.missed, ", ")}")
      if r.reaches != [], do: Mix.shell().info("    REACHES: #{Enum.join(r.reaches, " | ")}")
    end

    t = InterlocutorEval.totals(results)
    {rm, rt} = t.recall
    {gm, gt} = t.grounding_recall
    {pp, pt} = t.precision

    {gpm, gpt} =
      Enum.reduce(results, {0, 0}, fn r, {a, b} ->
        {x, y} = r.grounding_precision
        {a + x, b + y}
      end)

    Mix.shell().info(
      "\n  TOTAL: grounding-recall #{gm}/#{gt}  grounding-prec #{gpm}/#{gpt}  query-recall #{rm}/#{rt}  query-prec #{pp}/#{pt}"
    )
  end
end
