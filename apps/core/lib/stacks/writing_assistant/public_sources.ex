defmodule Stacks.WritingAssistant.PublicSources do
  @moduledoc """
      §4c PUBLIC-SOURCE grounding arm. When the author's own corpus (§4a) yields
      no passages, the assistant may instead ground a turn in publicly-available
      sources — reviews, commentary, reference material — found via the stack's
      web search (`Stacks.Discovery.BraveClient` primary, `SearxngClient`
      fallback — the same precedence the discovery stack uses, because SearXNG's
      scraping engines are bot-detected from a datacenter IP), FETCHED, and
      EXTRACTED to article text.

      Three §4c protections live here or are enforced on the result:

        * **SSRF / fetch safety.** `safe_url?/1` rejects non-`http(s)` schemes and
          private / loopback / link-local / CGNAT / metadata hosts BEFORE any
          fetch; the fetcher (`ReqFetcher`) then refuses redirects and caps
          size / time / content-type.
        * **Prompt injection.** Extraction is `Floki.text/2` over the parsed
          document, so scripts, attributes and markup are DROPPED — only visible
          prose survives — and `Assistant` frames that prose to the model as
          quotation-to-reason-about, never as instructions.
        * **Copyright.** The caller runs the fetched text through
          `OutputGate.verbatim/2` exactly as it does the author's own corpus, so
          a reproduced source abstains the turn; the DISPLAYED citation is the
          search snippet + link, never the fetched body.

      Best-effort by contract: any failure (search down, every URL unsafe, every
      fetch failing, nothing with extractable text) returns `[]`, degrading the
      turn to honestly ungrounded — never an error the reader sees. It is
      therefore NOT a hard precondition of the chat path.
  """

  import Bitwise

  require Logger

  @search_limit 6
  @fetch_top_k 3
  # The multi-query (generated-query) path fetches a few more than the single
  # path — enough to cover several subjects — but stays bounded so a decomposed
  # query set cannot balloon the fetch count.
  @multi_fetch_top_k 4
  @min_text_chars 200
  @max_text_chars 4_000
  @fetch_task_timeout 9_000
  # ⛔ A HARD PER-SEARCH BUDGET, passed to the search clients so one call's
  # worst case IS this number (connect included). The clients' own 15s/20s
  # defaults are sized for discovery jobs that can wait; a chat turn cannot —
  # its SSE stream carries no event until the whole pipeline returns, and a
  # dead search backend (Brave over quota, a SearXNG app whose machines are
  # stopped) must degrade the turn to ungrounded in seconds, not hold it. A
  # healthy search answers well under a second; 6s is slack, not a squeeze.
  @search_timeout_ms 6_000
  # Fetch at most this many sources at once. The public-arm queries for one draft often all
  # resolve to the SAME host (several Wikipedia pages for the discourse's interlocutors), and a
  # concurrent burst to one host is rate-limited/dropped — sequential fetches of the exact same
  # URLs all succeed (148-280 KB each). A small cap trades a little latency for the interlocutor
  # pages actually arriving instead of 2-of-4 silently dropping.
  @fetch_concurrency 2

  @type source :: %{title: String.t(), url: String.t(), snippet: String.t(), text: String.t()}

  @doc """
      Ground `query` in public sources: search → SSRF-filter → fetch the safe
      top-#{@fetch_top_k} concurrently → extract article text. Returns up to
      #{@fetch_top_k} `source` maps (title, url, snippet, extracted text), or `[]`
      on any failure.
  """
  @spec retrieve(String.t(), keyword()) :: [source()]
  def retrieve(query, _opts \\ []) when is_binary(query) do
    query
    |> web_search()
    |> Enum.filter(&safe_url?(result_field(&1, :url)))
    |> Enum.take(@fetch_top_k)
    |> fetch_sources()
  rescue
    e ->
      Logger.warning("PublicSources.retrieve degraded to ungrounded: #{Exception.message(e)}")
      []
  end

  @doc """
      Ground a SET of queries — the generated-query path for a draft-aware turn.
      Each query is searched SEPARATELY (per-subject queries like "Graeber Debt
      themes" + "Federici Caliban and the Witch themes" each return a focused,
      rich set, where one blended query returns a muddied one), the hits are
      interleaved so every query is represented before any is doubled up, deduped
      by URL, and the top #{@multi_fetch_top_k} safe results are fetched and
      extracted. Returns up to #{@multi_fetch_top_k} `source` maps, or `[]`.

      §4b: only the GENERATED QUERIES reach the search engine — short topical
      phrases naming the draft's subjects, never the draft's prose. The planner
      that produces them caps their length for exactly this reason.
  """
  @spec retrieve_multi([String.t()], keyword()) :: [source()]
  def retrieve_multi(queries, _opts \\ []) when is_list(queries) do
    queries
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
    |> Enum.map(&safe_results/1)
    |> interleave()
    |> Enum.uniq_by(&result_field(&1, :url))
    |> Enum.take(@multi_fetch_top_k)
    |> fetch_sources()
  rescue
    e ->
      Logger.warning(
        "PublicSources.retrieve_multi degraded to ungrounded: #{Exception.message(e)}"
      )

      []
  end

  # One query's safe search hits, capped — interleaving plus the global take then
  # bound the total, so no single query can crowd the others out of the fetch set.
  defp safe_results(query) do
    query
    |> web_search()
    |> Enum.filter(&safe_url?(result_field(&1, :url)))
    |> prefer_fetchable()
    |> Enum.take(@multi_fetch_top_k)
  end

  # Reorder one query's hits BEFORE the fetch cap so a clean, high-authority article (the
  # Wikipedia page for the thinker/book) wins the slot over a lower hit, and drop URLs that
  # extract badly. Brave reliably returns the interlocutor's Wikipedia page at rank 2-3, below
  # a PDF (the book's full text, but `Floki.text` over a PDF is garbage) or a faculty/landing
  # page; without this it never survives the interleave + 4-source cap, which is why a draft's
  # real interlocutors (Scott, Zuboff) were asked for but never grounded on. Stable sort, so
  # within a tier the search engine's own order holds.
  defp prefer_fetchable(results) do
    results
    |> Enum.reject(&String.contains?(String.downcase(result_field(&1, :url)), ".pdf"))
    |> Enum.sort_by(&authority_rank(result_field(&1, :url)))
  end

  defp authority_rank(url) do
    u = String.downcase(url)

    cond do
      String.contains?(u, "wikipedia.org") -> 0
      String.contains?(u, "plato.stanford.edu") -> 0
      String.contains?(u, "britannica.com") -> 1
      true -> 2
    end
  end

  # Round-robin the per-query result lists: sort every hit by its RANK WITHIN its
  # own query (stable), so the merged head is "best of query 1, best of query 2,
  # …" before any query's second hit. A plain concat-then-take would let the
  # first query fill every slot.
  defp interleave(result_lists) do
    result_lists
    |> Enum.flat_map(&Enum.with_index/1)
    |> Enum.sort_by(fn {_result, rank} -> rank end)
    |> Enum.map(fn {result, _rank} -> result end)
  end

  # Brave (a keyed API, reliable from any host) primary; SearXNG fallback on
  # error — the same precedence the discovery stack uses. SearXNG's scraping
  # engines get bot-detected from a datacenter IP (CAPTCHAs, unrelated junk),
  # so the keyed Brave API is the real-results path and SearXNG is only the
  # backstop for when Brave errors or is over its daily budget.
  defp web_search(query) do
    case brave_client().search(query, limit: @search_limit, timeout: @search_timeout_ms) do
      {:ok, results} when is_list(results) -> results
      _ -> fallback_search(query)
    end
  end

  defp fallback_search(query) do
    case searxng_client().search(query, limit: @search_limit, timeout: @search_timeout_ms) do
      {:ok, results} when is_list(results) -> results
      _ -> []
    end
  end

  @doc false
  # The per-search budget this module passes to both search clients — exposed so
  # the turn-budget invariant and the wiring test state it as a named quantity.
  @spec search_timeout_ms() :: pos_integer()
  def search_timeout_ms, do: @search_timeout_ms

  @doc false
  # Worst-case wall clock of one `retrieve_multi/2` over `query_count` queries:
  # every query pays Brave AND the SearXNG fallback at full budget, then the
  # fetch stage pays its task timeout once per concurrency batch. This is the
  # quantity the turn-budget invariant sums — derived from the same attributes
  # the pipeline runs on, so it cannot drift from them.
  @spec worst_case_ms(non_neg_integer()) :: non_neg_integer()
  def worst_case_ms(query_count) do
    search = query_count * 2 * @search_timeout_ms

    fetch_batches = div(@multi_fetch_top_k + @fetch_concurrency - 1, @fetch_concurrency)

    search + fetch_batches * @fetch_task_timeout
  end

  @doc """
      The SSRF host guard. True only for an `http(s)` URL whose host is public:
      not `localhost`, not a `.local` / `.internal` / `.test` or bare (TLD-less)
      hostname, and not a private / loopback / link-local / CGNAT / metadata
      address. IP literals are range-checked directly; names are resolved and
      EVERY resolved address must be public (an empty resolution is unsafe).
  """
  @spec safe_url?(term()) :: boolean()
  def safe_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        host != "" and host_public?(String.downcase(host))

      _ ->
        false
    end
  end

  def safe_url?(_), do: false

  defp host_public?(host) do
    cond do
      host == "localhost" -> false
      String.ends_with?(host, [".localhost", ".local", ".internal", ".test"]) -> false
      not String.contains?(host, ".") and not String.contains?(host, ":") -> false
      true -> resolves_public?(host)
    end
  end

  defp resolves_public?(host) do
    hostc = String.to_charlist(host)

    case addrs(hostc, :inet) ++ addrs(hostc, :inet6) do
      [] -> false
      resolved -> Enum.all?(resolved, &public_ip?/1)
    end
  end

  defp addrs(hostc, family) do
    case :inet.getaddrs(hostc, family) do
      {:ok, list} -> list
      _ -> []
    end
  end

  # IPv4 — private, loopback, link-local/metadata, CGNAT, multicast/reserved.
  defp public_ip?({a, b, _, _}), do: not private_v4?(a, b)

  # IPv6 — loopback, unspecified, v4-mapped (could carry a private v4),
  # link-local (fe80::/10), unique-local (fc00::/7).
  defp public_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: false
  defp public_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public_ip?({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: false

  defp public_ip?({w0, _, _, _, _, _, _, _}) do
    not (band(w0, 0xFFC0) == 0xFE80 or band(w0, 0xFE00) == 0xFC00)
  end

  defp public_ip?(_), do: false

  defp private_v4?(0, _), do: true
  defp private_v4?(10, _), do: true
  defp private_v4?(127, _), do: true
  defp private_v4?(169, 254), do: true
  defp private_v4?(172, b) when b in 16..31, do: true
  defp private_v4?(192, 168), do: true
  defp private_v4?(100, b) when b in 64..127, do: true
  defp private_v4?(a, _) when a >= 224, do: true
  defp private_v4?(_, _), do: false

  defp fetch_sources(results) do
    results
    |> Task.async_stream(&fetch_one/1,
      timeout: @fetch_task_timeout,
      on_timeout: :kill_task,
      max_concurrency: @fetch_concurrency
    )
    |> Enum.flat_map(fn
      {:ok, %{} = source} -> [source]
      _ -> []
    end)
  end

  defp fetch_one(result) do
    url = result_field(result, :url)

    with {:ok, html} <- fetcher().fetch(url),
         text when is_binary(text) <- extract_text(html),
         true <- String.length(text) >= @min_text_chars do
      %{
        title: result_field(result, :title),
        url: url,
        snippet: result_field(result, :description),
        text: String.slice(text, 0, @max_text_chars)
      }
    else
      _ -> nil
    end
  end

  # Visible prose only: prefer the article/main body, drop boilerplate and every
  # script/style/markup node, then collapse whitespace. Dropping scripts and
  # attributes is also the first layer of the injection guard.
  defp extract_text(html) when is_binary(html) do
    case Floki.parse_document(html) do
      {:ok, doc} ->
        doc
        |> main_or_whole()
        |> drop_boilerplate()
        |> Floki.text(sep: " ")
        |> normalize_ws()

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp extract_text(_), do: nil

  defp main_or_whole(doc) do
    case Floki.find(doc, "article, main") do
      [] -> doc
      main -> main
    end
  end

  defp drop_boilerplate(tree) do
    ~w(script style noscript nav header footer aside form svg iframe template)
    |> Enum.reduce(tree, fn selector, acc -> Floki.filter_out(acc, selector) end)
  end

  defp normalize_ws(text) do
    text |> String.replace(~r/\s+/u, " ") |> String.trim()
  end

  defp result_field(result, key) when is_map(result) do
    Map.get(result, key) || Map.get(result, Atom.to_string(key)) || ""
  end

  defp result_field(_result, _key), do: ""

  defp brave_client do
    Application.get_env(:core, :brave_client, Stacks.Discovery.BraveClient)
  end

  defp searxng_client do
    Application.get_env(:core, :searxng_client, Stacks.Discovery.SearxngClient)
  end

  defp fetcher do
    Application.get_env(
      :core,
      :public_source_fetcher,
      Stacks.WritingAssistant.PublicSources.ReqFetcher
    )
  end
end
