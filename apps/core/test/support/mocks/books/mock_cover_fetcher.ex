defmodule Stacks.Books.MockCoverFetcher do
  @moduledoc """
  Test seam for `:cover_fetcher`. Reads its response from the `:mock_cover_fetch`
  application env — global, so it crosses the `Task.async_stream` the resolver
  runs candidates in — and defaults to a no-network error. The cover-corroboration
  gate is OFF by default in test, so this is normally never reached; the default
  guarantees that a test which turns the gate on without stubbing a cover cannot
  leak to the live internet.
  """

  @spec fetch_b64(String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch_b64(url) do
    case Application.get_env(:core, :mock_cover_fetch, {:error, :cover_fetch_disabled_in_test}) do
      # A map keys responses by URL substring, so cover-SELECT tests can give
      # the ranked winner and its alternates DIFFERENT covers.
      %{} = by_pattern -> matching_response(by_pattern, url)
      response -> response
    end
  end

  defp matching_response(by_pattern, url) do
    Enum.find_value(by_pattern, {:error, :cover_fetch_disabled_in_test}, fn {pattern, resp} ->
      if String.contains?(url, pattern), do: resp
    end)
  end
end
