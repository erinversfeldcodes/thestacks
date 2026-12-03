defmodule Stacks.WritingAssistant.PublicSources.ReqFetcher do
  @moduledoc """
      The production fetcher for the §4c public-source arm, carrying the
      fetch-safety half of the SSRF guard (the host/IP half is
      `PublicSources.safe_url?/1`, applied BEFORE this is ever called):

        * redirects are NOT followed — a 3xx to an internal host cannot be
          chased past the host guard;
        * the request is time-capped (connect + receive) and the body is
          size-capped after read;
        * only `text/html` is accepted — never a PDF, image, or other type.

      Known residual: DNS rebinding between the caller's resolve in
      `safe_url?/1` and Finch's own connect is not closed here (it would need
      connecting to the validated IP with a pinned Host header). Tracked as a
      follow-up; the host guard plus no-redirect posture covers the common SSRF
      vectors.
  """

  @behaviour Stacks.WritingAssistant.PublicSourceFetcherBehaviour

  @max_bytes 2_000_000
  @receive_timeout 6_000
  @connect_timeout 4_000

  @impl true
  def fetch(url) do
    req =
      Req.new(
        url: url,
        redirect: false,
        max_retries: 0,
        decode_body: false,
        receive_timeout: @receive_timeout,
        connect_options: [timeout: @connect_timeout],
        finch: Stacks.Finch
      )

    case Req.request(req) do
      {:ok, %Req.Response{status: 200} = resp} ->
        with :ok <- ensure_html(resp), :ok <- ensure_size(resp.body) do
          {:ok, resp.body}
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp ensure_html(resp) do
    ct = resp |> Req.Response.get_header("content-type") |> List.first() || ""
    if String.contains?(ct, "text/html"), do: :ok, else: {:error, :not_html}
  end

  defp ensure_size(body) when is_binary(body) and byte_size(body) <= @max_bytes, do: :ok
  defp ensure_size(body) when is_binary(body), do: {:error, :too_large}
  defp ensure_size(_), do: {:error, :not_binary}
end
