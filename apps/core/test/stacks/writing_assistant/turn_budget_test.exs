defmodule Stacks.WritingAssistant.TurnBudgetTest do
  @moduledoc """
      The arithmetic that keeps a worst-case assistant turn inside the E2E
      client's per-attempt window.

      A chat turn's SSE stream carries NO event until the whole pipeline
      returns, so the only fail-fast guarantee the reader (and the E2E retry
      loop) has is that the pipeline's phases, each at its own worst case,
      sum to less than the window the client waits before retrying. This
      invariant held only by accident until 2026-12-28, when three wedged
      dialogue calls at the then-300s ceiling silently ate two full 900s test
      budgets — stated here as arithmetic over named quantities, the same way
      `Stacks.AI.Client` states its ceiling against Modal's deadline.
  """
  use ExUnit.Case, async: true

  alias Stacks.AI.ModalDialogueClient
  alias Stacks.WritingAssistant.{Assistant, PublicSources}

  # Mirrored from e2e/tests/writing-corpus-do-not-retrieve.spec.ts —
  # `sendTurnUntilReply` races the reply bubble against the error bubble for
  # this long per attempt. Change that budget and this constant together.
  @client_attempt_budget_ms 320_000

  # What the summed phases do NOT price: the corpus/craft pgvector queries
  # (bounded by Ecto's own default timeout), frame assembly, and the SSE write.
  @unpriced_slack_ms 35_000

  test "a worst-case turn terminates inside the E2E client's per-attempt budget" do
    # The phases of one turn, each at its hard ceiling:
    #   * two /embed calls (the query embed, then the semantic rank)
    #   * three dialogue completes (query plan, generation, verbatim retry)
    #   * the public arm: every planned query paying Brave AND the SearXNG
    #     fallback at full budget, plus the fetch batches
    worst =
      2 * Assistant.embed_budget_ms() +
        3 * ModalDialogueClient.receive_timeout_ms() +
        PublicSources.worst_case_ms(Assistant.max_public_queries())

    assert worst + @unpriced_slack_ms <= @client_attempt_budget_ms,
           "a worst-case assistant turn (#{worst}ms + #{@unpriced_slack_ms}ms unpriced slack) " <>
             "no longer fits the E2E client's #{@client_attempt_budget_ms}ms per-attempt budget — " <>
             "a dead backend would again hold a silent SSE stream past the retry loop's patience"
  end
end
