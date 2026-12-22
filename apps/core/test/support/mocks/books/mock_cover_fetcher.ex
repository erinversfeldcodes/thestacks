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
  def fetch_b64(_url),
    do: Application.get_env(:core, :mock_cover_fetch, {:error, :cover_fetch_disabled_in_test})
end
