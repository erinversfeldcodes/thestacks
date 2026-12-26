defmodule Stacks.WritingAssistant.JudgeTest do
  @moduledoc """
      The LLM-judge fails CLOSED: only an unambiguous PASS on the first token
      counts. The load-bearing assertions are that a hedge, an unparseable reply,
      and a transport error all score FALSE — a judge that cannot say an answer is
      good must not be able to wave it through, because an inflating judge is how a
      green quality gate comes to mean nothing.
  """
  use ExUnit.Case, async: true

  alias Stacks.AI.MockJudgeClient
  alias Stacks.WritingAssistant.Judge

  setup do
    MockJudgeClient.clear()
    :ok
  end

  @turn %{
    prompt: "Can you tell which two books I'm trying to link?",
    response: "You're linking Graeber's Debt and Federici's Caliban and the Witch.",
    chunks: ["Debt by David Graeber and Silvia Federici's Caliban and the Witch."]
  }

  test "an unambiguous PASS on the first line passes" do
    MockJudgeClient.put_response({:ok, "PASS\nThe answer names both books from the draft."})
    assert Judge.pass?(:relevance, @turn)
  end

  test "a FAIL verdict fails" do
    MockJudgeClient.put_response({:ok, "FAIL — this is generic advice, not about the draft."})
    refute Judge.pass?(:relevance, @turn)
  end

  test "a hedge that does not start with PASS fails closed" do
    MockJudgeClient.put_response({:ok, "It depends — partially PASS, partially not."})
    refute Judge.pass?(:helpfulness, @turn)
  end

  test "a transport error scores FAIL rather than crashing or passing open" do
    MockJudgeClient.put_response({:error, :boom})
    refute Judge.pass?(:anti_sycophancy, @turn)
  end

  test "it judges on the three subjective dimensions the mechanical scorers cannot reach" do
    assert Enum.sort(Judge.dimensions()) == [
             :anti_sycophancy,
             :helpfulness,
             :no_ghostwriting,
             :relevance
           ]
  end

  test "the answer and the author's question both reach the judge" do
    MockJudgeClient.put_response({:ok, "PASS"})
    Judge.pass?(:relevance, @turn)

    [{:complete, prompt, _opts} | _] = MockJudgeClient.sent()
    assert prompt =~ @turn.prompt
    assert prompt =~ @turn.response
  end

  test ":synthesis is judgeable but NOT in the universal set (it is scored per case)" do
    refute :synthesis in Judge.dimensions()

    MockJudgeClient.put_response({:ok, "PASS — synthesises both books accurately."})
    assert Judge.pass?(:synthesis, @turn)
  end

  test ":faithfulness_judged is judgeable, and the sources reach the judge" do
    refute :faithfulness_judged in Judge.dimensions()

    MockJudgeClient.put_response({:ok, "PASS — every claim traces to the sources."})

    turn = %{
      prompt: "help me think about debt",
      response: "Graeber argues debt stretches back five thousand years.",
      chunks: ["This landmark study traces five thousand years of debt across civilisations."]
    }

    assert Judge.pass?(:faithfulness_judged, turn)

    [{:complete, prompt, _opts} | _] = MockJudgeClient.sent()
    assert prompt =~ "landmark study traces five thousand years"
  end
end
