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

  # Finch does not follow redirects, and covers.openlibrary.org answers its
  # /b/isbn/ URLs with a 302 to the archive.org image host — measured live:
  # every keyless OL cover read {:cover_fetch_status, 302} and the source was
  # dead on arrival. Bounded hops; a redirect without a Location, or past the
  # bound, reports the status like any other non-200.
  @max_redirects 3

  @spec fetch_b64(String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch_b64(url) when is_binary(url), do: fetch_b64(url, @max_redirects)

  defp fetch_b64(url, hops_left) do
    result =
      Finch.request(Finch.build(:get, url), Stacks.Finch,
        receive_timeout: 10_000,
        request_timeout: 15_000
      )

    case result do
      {:ok, %Finch.Response{status: status, headers: headers}}
      when status in [301, 302, 303, 307, 308] and hops_left > 0 ->
        case redirect_target(headers, url) do
          nil -> {:error, {:cover_fetch_status, status}}
          next -> fetch_b64(next, hops_left - 1)
        end

      other ->
        to_b64(other)
    end
  end

  @doc false
  @spec redirect_target([{String.t(), String.t()}], String.t()) :: String.t() | nil
  def redirect_target(headers, base_url) do
    with {_, location} <- List.keyfind(headers, "location", 0),
         %URI{scheme: scheme} = uri when scheme in ["http", "https"] <-
           URI.merge(base_url, location) do
      URI.to_string(uri)
    else
      _ -> nil
    end
  end

  @doc false
  @spec to_b64({:ok, Finch.Response.t()} | {:error, term()}) ::
          {:ok, String.t()} | {:error, term()}
  def to_b64({:ok, %Finch.Response{status: 200, body: body}}) when byte_size(body) > 0,
    do: {:ok, Base.encode64(body)}

  def to_b64({:ok, %Finch.Response{status: status}}), do: {:error, {:cover_fetch_status, status}}
  def to_b64({:error, reason}), do: {:error, {:cover_fetch, reason}}
end
