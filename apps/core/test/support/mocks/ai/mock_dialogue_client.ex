defmodule Stacks.AI.MockDialogueClient do
  @moduledoc """
      Mock writing-assistant DIALOGUE client for tests.

      A transport fake: responses are stored in the process dictionary so each
      test process is isolated and tests can run with `async: true`. Unmatched
      calls return a canned, non-empty coaching answer.

          MockDialogueClient.put_response({:ok, "Here is a question to consider."})
          MockDialogueClient.put_response({:error, :boom})

      Every call is recorded, in order, with the text it was handed — `sent/0`.
      A routing seam is only proved by what DID (or did not) cross it, and an
      unrecorded mock cannot tell "the switch selected this client" apart from
      "the client was never reached".

      The real budget check and cost metering live in `Stacks.AI.ModalDialogueClient`
      and are covered by its own suite against the real client; this fake does
      not reproduce them.
  """

  @behaviour Stacks.AI.DialogueClientBehaviour

  @sent_key {__MODULE__, :sent}
  @queue_key {__MODULE__, :queue}

  # A generic coaching line — non-empty, a binary, and NOT a reproduction of any
  # retrieved span, so the output gate's verbatim check passes over it.
  @default "What are you trying to work out here, and what in your own earlier writing speaks to it?"

  @impl true
  def complete(prompt, opts \\ []) do
    record({:complete, prompt, opts})

    # A queued response (via `put_responses/1`) is consumed in order — so a test
    # can give the FIRST call one answer and the SECOND another, which is what the
    # verbatim-retry path needs. When the queue is empty it falls back to the
    # single `put_response/1` value, or the canned default.
    case Process.get(@queue_key) do
      [next | rest] ->
        Process.put(@queue_key, rest)
        next

      _ ->
        get_response({:ok, @default})
    end
  end

  @impl true
  def warmup do
    record({:warmup})
    :ok
  end

  defp get_response(default) do
    case Process.get(__MODULE__) do
      nil -> default
      response -> response
    end
  end

  defp record(call) do
    Process.put(@sent_key, Process.get(@sent_key, []) ++ [call])
  end

  @doc """
      Everything handed to the client in this test process, oldest first, as
      `{:complete, prompt, opts}`.
  """
  @spec sent() :: [tuple()]
  def sent, do: Process.get(@sent_key, [])

  @doc "Register a response for the current test process."
  @spec put_response({:ok, String.t()} | {:error, term()}) :: term()
  def put_response(response), do: Process.put(__MODULE__, response)

  @doc "Register responses consumed in order, one per `complete/2` call."
  @spec put_responses([{:ok, String.t()} | {:error, term()}]) :: term()
  def put_responses(responses) when is_list(responses), do: Process.put(@queue_key, responses)

  @doc "Clear registered responses and the record of calls for the current process."
  @spec clear() :: term()
  def clear do
    Process.delete(@sent_key)
    Process.delete(@queue_key)
    Process.delete(__MODULE__)
  end
end
