defmodule Stacks.Discovery.MockBraveClient do
  @moduledoc """
      Mock Brave Search client for tests.

      Responses are stored in the process dictionary so each test process is
      isolated and tests can run with `async: true`.

      ## Usage

          MockBraveClient.put_response({:ok, [%{title: "Author Blog", url: "https://author.com", description: "..."}]})

  """

  @behaviour Stacks.Discovery.BraveClientBehaviour

  @impl true
  def search(query, _opts \\ []) do
    Process.put({__MODULE__, :searched}, Process.get({__MODULE__, :searched}, []) ++ [query])

    case Process.get({__MODULE__, :response}) do
      nil -> {:ok, []}
      response -> response
    end
  end

  @doc "Register a response to return for the next search call."
  def put_response(response) do
    Process.put({__MODULE__, :response}, response)
  end

  @doc "The queries this client was asked to search, in order — proves WHICH queries crossed the seam."
  def searched, do: Process.get({__MODULE__, :searched}, [])

  @doc "Clear the registered response and the record of searched queries for the current process."
  def clear do
    Process.delete({__MODULE__, :response})
    Process.delete({__MODULE__, :searched})
  end
end
