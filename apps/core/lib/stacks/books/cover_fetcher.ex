defmodule Stacks.Books.CoverFetcher do
  @moduledoc """
  Fetches a book cover's raw image bytes (base64) for the cover-corroboration
  gate (`Stacks.Moderation`). Unlike `Stacks.Books.HttpClient.get/1`, which
  decodes JSON and logs an allow-listed URL, this fetches opaque bytes from a
  third party's cover URL (Google Books `imageLinks`, Open Library covers) and
  does NOT log it — the query parameters are the provider's and cannot be
  enumerated (the 2026-10-15 removal of `get_binary/1` is why that matters).

  It lives behind the `:cover_fetcher` seam so a test can swap it and never
  reach the live internet. The Finch call and the response handling are split so
  the latter — all the branching — is unit-testable without a live request.
  """

  @spec fetch_b64(String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch_b64(url) when is_binary(url) do
    to_b64(
      Finch.request(Finch.build(:get, url), Stacks.Finch,
        receive_timeout: 10_000,
        request_timeout: 15_000
      )
    )
  end

  @doc false
  @spec to_b64({:ok, Finch.Response.t()} | {:error, term()}) ::
          {:ok, String.t()} | {:error, term()}
  def to_b64({:ok, %Finch.Response{status: 200, body: body}}) when byte_size(body) > 0,
    do: {:ok, Base.encode64(body)}

  def to_b64({:ok, %Finch.Response{status: status}}), do: {:error, {:cover_fetch_status, status}}
  def to_b64({:error, reason}), do: {:error, {:cover_fetch, reason}}
end
