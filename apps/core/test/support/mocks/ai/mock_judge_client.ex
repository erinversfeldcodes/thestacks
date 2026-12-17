defmodule Stacks.AI.MockJudgeClient do
  @moduledoc """
      Pure transport fake for the writing-assistant eval JUDGE.

      Unlike `MockTogetherClient`, it does NOT touch the budget or the database:
      the judge is eval-time scoring, not the production LLM path, so its fake
      needs a DB sandbox no more than the judge needs a budget charge. Responses
      live in the process dictionary (so judge tests run `async: true` without a
      `DataCase`), and every call is recorded via `sent/0`.

          MockJudgeClient.put_response({:ok, "PASS"})
          MockJudgeClient.put_response({:error, :boom})
  """

  @behaviour Stacks.AI.TogetherClientBehaviour

  @sent_key {__MODULE__, :sent}

  # A bare "FAIL" default, so a turn whose test forgot to arm a verdict scores
  # against the answer rather than silently passing.
  @default "FAIL"

  @impl true
  def complete(prompt, opts \\ []) do
    Process.put(@sent_key, Process.get(@sent_key, []) ++ [{:complete, prompt, opts}])

    case Process.get(__MODULE__) do
      nil -> {:ok, @default}
      response -> response
    end
  end

  @doc "Everything handed to the judge in this process, oldest first."
  def sent, do: Process.get(@sent_key, [])

  @doc "Register the verdict the judge returns for the current test process."
  def put_response(response), do: Process.put(__MODULE__, response)

  @doc "Clear the registered verdict and the record of calls."
  def clear do
    Process.delete(@sent_key)
    Process.delete(__MODULE__)
  end
end
