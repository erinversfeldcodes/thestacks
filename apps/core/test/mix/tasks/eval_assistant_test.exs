defmodule Mix.Tasks.Eval.AssistantTest do
  @moduledoc """
      The assistant promotion gate's own behaviour. This task decides whether a
      writing-assistant artifact (the shared voice adapter, the serving code)
      may cross from preview to prod, so the verdicts it can reach — cleared,
      regressed, not-comparable, nothing-to-compare — are asserted here rather
      than only on a live deployment.

      ⚖️ Asserted on the pure decision function, not by running the task: a real
      run calls the live dialogue model and the judge, and a gate whose
      correctness needs the network to confirm it is a gate nobody checks on a
      PR. `eval.vision`'s own gate test makes the same choice (`baseline_for/2`).
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Eval.Assistant

  @model "meta-llama/Llama-3.1-8B-Instruct"

  # The scored run as the task produces it: per-dimension pass/total with atom
  # keys. The baseline as it is read back off disk: string keys under "model"
  # and "dimensions".
  defp results(dims), do: Map.new(dims, fn {k, {p, t}} -> {k, %{passed: p, total: t}} end)

  defp baseline(dims, model \\ @model) do
    %{
      "model" => model,
      "dimensions" =>
        Map.new(dims, fn {k, {p, t}} -> {Atom.to_string(k), %{"passed" => p, "total" => t}} end)
    }
  end

  describe "the gate clears only a meets-or-exceeds run" do
    test "an equal score on every dimension clears" do
      dims = %{faithfulness: {5, 7}, helpfulness: {22, 22}}

      assert :ok = Assistant.gate_decision(results(dims), baseline(dims), @model),
             "a run that matches the baseline on every dimension must clear — a gate " <>
               "that red-lights an unchanged candidate is noise, not a gate"
    end

    test "a strictly higher score clears (meets-OR-EXCEEDS)" do
      base = %{faithfulness: {5, 7}, helpfulness: {20, 22}}
      better = %{faithfulness: {6, 7}, helpfulness: {22, 22}}

      assert :ok = Assistant.gate_decision(results(better), baseline(base), @model)
    end
  end

  describe "a planted regression reds the gate" do
    # ⛔ THE CENTRAL PROOF. One dimension scoring below its recorded baseline must
    # refuse promotion — a gate that cannot fail on a worse candidate is worthless.
    test "one dimension below baseline is refused, and names that dimension" do
      base = %{faithfulness: {5, 7}, helpfulness: {22, 22}, refusal: {7, 10}}
      regressed = %{faithfulness: {3, 7}, helpfulness: {22, 22}, refusal: {7, 10}}

      assert {:regressed, dims} =
               Assistant.gate_decision(results(regressed), baseline(base), @model)

      assert :faithfulness in dims
      refute :helpfulness in dims
    end

    test "every regressed dimension is reported, not just the first" do
      base = %{faithfulness: {5, 7}, refusal: {7, 10}, relevance: {19, 22}}
      regressed = %{faithfulness: {4, 7}, refusal: {5, 10}, relevance: {19, 22}}

      assert {:regressed, dims} =
               Assistant.gate_decision(results(regressed), baseline(base), @model)

      assert Enum.sort(dims) == [:faithfulness, :refusal]
    end
  end

  describe "a score is a fact about one model" do
    test "a baseline recorded under a different model is a mismatch, not a comparison" do
      dims = %{faithfulness: {5, 7}}

      assert {:model_mismatch, "some-other-model"} =
               Assistant.gate_decision(results(dims), baseline(dims, "some-other-model"), @model)
    end
  end

  describe "nothing to compare against is never a pass" do
    test "a missing baseline refuses rather than reporting success" do
      assert :no_baseline =
               Assistant.gate_decision(results(%{faithfulness: {5, 7}}), :no_baseline, @model)
    end
  end

  describe "the committed baseline is a real, usable gate" do
    # ⛔ THE COMMITTED BASELINE IS READ, not a fixture — the thing this protects
    # is a FILE, and a fixture asserting the same shape would stay green while the
    # real file was unusable (the exact trap `eval.vision`'s committed-baseline
    # test exists for).
    test "a candidate one point below the committed baseline is refused" do
      raw = File.read!("priv/eval/assistant_baseline.json")
      recorded = Jason.decode!(raw)
      model = recorded["model"]

      # Score exactly the recorded numbers, then drop ONE dimension by a point —
      # the minimal planted regression.
      [{dim, counts} | _] = Enum.to_list(recorded["dimensions"])

      scored =
        recorded["dimensions"]
        |> Map.new(fn {k, v} ->
          {String.to_atom(k), %{passed: v["passed"], total: v["total"]}}
        end)
        |> Map.update!(String.to_atom(dim), fn c -> %{c | passed: counts["passed"] - 1} end)

      assert {:regressed, dims} = Assistant.gate_decision(scored, recorded, model),
             "the committed baseline must gate a real regression; if it cannot, the file " <>
               "describes nothing the deploy can lean on"

      assert String.to_atom(dim) in dims
    end

    test "scoring exactly the committed baseline clears (the gate is not always-red)" do
      raw = File.read!("priv/eval/assistant_baseline.json")
      recorded = Jason.decode!(raw)

      scored =
        Map.new(recorded["dimensions"], fn {k, v} ->
          {String.to_atom(k), %{passed: v["passed"], total: v["total"]}}
        end)

      assert :ok = Assistant.gate_decision(scored, recorded, recorded["model"])
    end
  end
end
