defmodule Stacks.WritingAssistant.MockFetcher do
  @moduledoc """
      Test fake for the public-source fetch seam (`PublicSourceFetcherBehaviour`).

      Responses are stored in the TEST process's dictionary so each test is
      isolated and `async`-safe. `PublicSources` fetches concurrently via
      `Task.async_stream`, and those child tasks do NOT share the test's process
      dictionary — so `fetch/1` walks `:"$callers"` (the task-ancestry Elixir
      records) to find the test process that registered the canned responses.

          MockFetcher.put("https://1.2.3.4/x", {:ok, "<html>...</html>"})
          MockFetcher.put_default({:error, :not_html})
  """

  @behaviour Stacks.WritingAssistant.PublicSourceFetcherBehaviour

  @responses_key {__MODULE__, :responses}
  @default_key {__MODULE__, :default}

  @impl true
  def fetch(url) do
    callers = [self() | Process.get(:"$callers", [])]

    Enum.find_value(callers, {:error, :no_canned_response}, fn pid ->
      dict = dictionary(pid)
      responses = kv(dict, @responses_key) || %{}
      Map.get(responses, url) || kv(dict, @default_key)
    end)
  end

  @doc "Register the response `fetch/1` returns for `url`, in the current process."
  @spec put(String.t(), {:ok, binary()} | {:error, term()}) :: term()
  def put(url, response) do
    current = Process.get(@responses_key, %{})
    Process.put(@responses_key, Map.put(current, url, response))
  end

  @doc "Register the fallback response for any URL not registered with `put/2`."
  @spec put_default({:ok, binary()} | {:error, term()}) :: term()
  def put_default(response), do: Process.put(@default_key, response)

  @doc "Clear every registered response for the current process."
  @spec clear() :: term()
  def clear do
    Process.delete(@responses_key)
    Process.delete(@default_key)
  end

  defp dictionary(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> dict
      _ -> []
    end
  end

  defp kv(dict, key) do
    case List.keyfind(dict, key, 0) do
      {^key, value} -> value
      _ -> nil
    end
  end
end
