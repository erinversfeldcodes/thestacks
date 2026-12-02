defmodule Stacks.WritingAssistant.DialogueMetricsTest do
  @moduledoc """
      The writing-assistant observability signals, asserted AT THE SCRAPE rather
      than at the emit — a declaration is not a reporter, and only a value coming
      back out of `/internal/metrics` proves the family is registered AND fired.

      Three families: the dialogue turn counter (by outcome), its latency
      distribution, and the per-turn feedback counter (by rating). Every
      assertion is a before/after delta because the PromEx registry is global and
      shared across the run; async: false for the same reason.

      ⚠️ No prompt, response or corpus text is asserted anywhere here, because
      none of it reaches a label — the only dimensions are the bounded literals
      `outcome` and `rating`.
  """
  use Core.DataCase, async: false

  import Stacks.Factory

  alias Stacks.AI.MockDialogueClient
  alias Stacks.WritingAssistant.{Assistant, Feedback}

  @turn_count "stacks_writing_assistant_dialogue_turn_count_total"
  @turn_duration_count "stacks_writing_assistant_dialogue_turn_duration_milliseconds_count"
  @feedback_count "stacks_writing_assistant_feedback_count_total"

  setup do
    MockDialogueClient.clear()
    on_exit(&MockDialogueClient.clear/0)
    :ok
  end

  defp scrape do
    Process.sleep(50)
    output = PromEx.get_metrics(Core.PromEx)
    refute output == :prom_ex_down, "Core.PromEx must be running for this test"
    output
  end

  # Sum of every series line for `family` whose labels contain `label` (e.g.
  # `outcome="success"`), as the exported value — the only number a dashboard
  # reader actually gets.
  defp series(family, label) do
    scrape()
    |> String.split("\n")
    |> Enum.filter(fn line ->
      String.starts_with?(line, family <> "{") and String.contains?(line, label)
    end)
    |> Enum.map(fn line ->
      line |> String.split(" ") |> List.last() |> Float.parse() |> elem(0)
    end)
    |> Enum.sum()
    |> round()
  end

  describe "dialogue turn metric" do
    test "a successful turn increments the success counter and its duration count" do
      user = insert(:user)

      before_count = series(@turn_count, ~s(outcome="success"))
      before_dur = series(@turn_duration_count, ~s(outcome="success"))

      assert {:ok, _result} = Assistant.respond(user.id, "What were the moors like at dawn?")

      assert series(@turn_count, ~s(outcome="success")) - before_count == 1,
             "a served turn must move the success counter by one"

      assert series(@turn_duration_count, ~s(outcome="success")) - before_dur == 1,
             "the latency distribution must observe one duration for the served turn"
    end

    # ⬛ ANTI-VACUITY for the pair: an error turn must move the ERROR series, not
    # the success one. A counter that fired on every turn regardless of outcome
    # would satisfy the success case above on its own.
    test "a failed turn increments the error counter and leaves success untouched" do
      user = insert(:user)
      MockDialogueClient.put_response({:error, :boom})

      before_error = series(@turn_count, ~s(outcome="error"))
      before_success = series(@turn_count, ~s(outcome="success"))

      assert {:error, :boom} = Assistant.respond(user.id, "What were the moors like at dawn?")

      assert series(@turn_count, ~s(outcome="error")) - before_error == 1,
             "a model failure must move the error counter by one"

      assert series(@turn_count, ~s(outcome="success")) - before_success == 0,
             "a failed turn must not touch the success series"
    end
  end

  describe "feedback metric" do
    test "an up rating increments the up counter" do
      user = insert(:user)
      insert(:blog_assistant_session, user: user, status: "active")

      before = series(@feedback_count, ~s(rating="up"))

      assert {:ok, _} = Feedback.record(user.id, %{turn_index: 0, rating: "up"})

      assert series(@feedback_count, ~s(rating="up")) - before == 1,
             "recording an up rating must move the up counter by one"
    end

    # ⬛ ANTI-VACUITY: a down rating must move the DOWN series, not the up one.
    test "a down rating increments the down counter and leaves up untouched" do
      user = insert(:user)
      insert(:blog_assistant_session, user: user, status: "active")

      before_down = series(@feedback_count, ~s(rating="down"))
      before_up = series(@feedback_count, ~s(rating="up"))

      assert {:ok, _} = Feedback.record(user.id, %{turn_index: 0, rating: "down"})

      assert series(@feedback_count, ~s(rating="down")) - before_down == 1,
             "recording a down rating must move the down counter by one"

      assert series(@feedback_count, ~s(rating="up")) - before_up == 0,
             "a down rating must not touch the up series"
    end
  end
end
