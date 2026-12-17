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

  # A descriptive User-Agent. Req's default library UA is rate-limited or blocked by Wikipedia
  # and major publications under concurrent load — which silently dropped the interlocutor
  # pages the planner found (Scott/Zuboff Wikipedia fetched 0-of-3 some runs). An honest,
  # named bot UA (no fabricated contact) is what those sites ask automated clients for.
  @user_agent "TheStacksWritingAssistant/1.0 (public-source grounding for a writing coach)"

  @impl true
  def fetch(url) do
    case Req.request(Req.new(req_options(url))) do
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

  @doc false
  # Exposed so a test can assert the production options never combine `:finch`
  # with `:connect_options` (the pairing Req rejects, which broke every fetch).
  def req_options(url) do
    [
      url: url,
      redirect: false,
      max_retries: 0,
      decode_body: false,
      receive_timeout: @receive_timeout,
      headers: [{"user-agent", @user_agent}]
    ] ++ transport()
  end

  # The shared Finch pool in production; a `Req.Test` stub in tests, so this
  # module's real option-building and response handling are EXERCISED rather than
  # mocked away. (The bug this guards: `finch:` and `connect_options:` together —
  # which Req rejects — went unseen because every test mocked the fetcher.)
  defp transport do
    Application.get_env(:core, :public_source_req_transport, finch: Stacks.Finch)
  end
end
