defmodule Stacks.WritingAssistant.TurnLogTest do
  @moduledoc """
      The turn log records what a turn DID — a prompt hash, outcome, grounding
      and span count — never the prompt or response text. `record/1` is
      best-effort: a bad write returns `:error` rather than raising into the
      response pipeline.
  """
  use Core.DataCase, async: true

  import Stacks.Factory

  alias Core.Repo
  alias Stacks.WritingAssistant.TurnLog

  test "hash_prompt/1 is a deterministic lowercase sha256" do
    assert TurnLog.hash_prompt("hello") == TurnLog.hash_prompt("hello")
    assert TurnLog.hash_prompt("hello") =~ ~r/\A[0-9a-f]{64}\z/
    refute TurnLog.hash_prompt("hello") == TurnLog.hash_prompt("goodbye")
  end

  test "record/1 hashes and drops a :prompt — the raw text never reaches the row" do
    user = insert(:user)

    {:ok, turn} =
      TurnLog.record(%{
        user_id: user.id,
        model: "m",
        outcome: "answered",
        grounded: true,
        span_count: 2,
        prompt: "a distinctive secret xyzzy-unit"
      })

    assert turn.prompt_sha256 == TurnLog.hash_prompt("a distinctive secret xyzzy-unit")

    reloaded = Repo.get(TurnLog, turn.id)
    values = reloaded |> Map.from_struct() |> Map.values()

    refute Enum.any?(values, &(is_binary(&1) and &1 =~ "xyzzy-unit")),
           "the raw prompt text leaked into a column"
  end

  test "record/1 returns :error on an unknown outcome, never raising" do
    user = insert(:user)

    assert :error =
             TurnLog.record(%{user_id: user.id, model: "m", outcome: "not_a_real_outcome"})
  end

  test "record/1 returns :error on a missing user_id, never raising" do
    assert :error = TurnLog.record(%{model: "m", outcome: "answered", prompt: "x"})
  end

  test "outcomes/0 lists the known outcomes" do
    assert "answered" in TurnLog.outcomes()
    assert "refused_ghostwriting" in TurnLog.outcomes()
    assert "llm_error" in TurnLog.outcomes()
  end
end
