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
  def search(query, opts \\ []) do
    Process.put({__MODULE__, :searched}, Process.get({__MODULE__, :searched}, []) ++ [query])
    Process.put({__MODULE__, :search_opts}, Process.get({__MODULE__, :search_opts}, []) ++ [opts])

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

  @doc "The opts each search call carried, in order — proves a caller's budget actually crossed the seam."
  def search_opts, do: Process.get({__MODULE__, :search_opts}, [])

  @doc "Clear the registered response and the record of searched queries for the current process."
  def clear do
    Process.delete({__MODULE__, :response})
    Process.delete({__MODULE__, :searched})
    Process.delete({__MODULE__, :search_opts})
  end
end
