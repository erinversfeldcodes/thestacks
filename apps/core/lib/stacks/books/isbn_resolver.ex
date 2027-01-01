defmodule Stacks.Books.ISBNResolver do
  @moduledoc """
      Resolves ISBNs to book metadata by querying Open Library (primary)
      and Google Books (fallback). Uses Finch for HTTP and Fuse circuit breakers
      for resilience.
  """

  require Logger

  alias Stacks.Books.CandidateScorer
  alias Stacks.Books.HttpClientBehaviour
  alias Stacks.Books.ISBN
  alias Stacks.Books.ISBNResolverCache
  alias Stacks.Books.TitleSearchCache

  @typedoc """
    Closed set of error reasons returned by `resolve/1`. Extends the
    underlying `HttpClientBehaviour.error_reason` with two resolver-level
    reasons: `:not_found` (no upstream returned a match) and
    `:circuit_open` (the relevant Fuse breaker is blown). Adding a new
    reason here requires adding a matching clause in
    `Stacks.Workers.EnrichBookJob.outcome_tag/1` and in `determination/1` —
    both are written without a catch-all, so dialyzer enforces the
    exhaustiveness end-to-end.
  """
  @type error_reason ::
          HttpClientBehaviour.error_reason()
          | :not_found
          | :circuit_open

  @doc """
      Whether a failure said something about the *ISBN* or about *us*.

      Only `:not_found` (both upstreams answered; neither knows the ISBN) is a
      fact about the book. Everything else — blown fuse, 5xx, unparseable body,
      timeout — is a fact about the lookup, and retrying may answer differently.
      No catch-all on purpose (mirrors `VisionError.determination/1`): a new
      `error_reason/0` must be classified here before it ships, instead of
      defaulting to "the book's fault".
  """
  @spec determination(error_reason()) :: :not_found | :unavailable
  def determination(:not_found), do: :not_found
  def determination(:circuit_open), do: :unavailable
  def determination(:unexpected_status), do: :unavailable
  def determination(:malformed_response), do: :unavailable
  def determination(:transport_error), do: :unavailable
  def determination(:timeout), do: :unavailable

  @doc """
      True when `reason` is a member of `error_reason/0`.

      Callers that receive failures from more than one source — `Stacks.Books.confirm/2`
      hands back changesets and `Stacks.Shelving` errors alongside resolver ones — use
      this to decide whether `determination/1` applies, instead of assuming it does
      and being met with a `FunctionClauseError`. Mirrors
      `Stacks.AI.VisionError.vision_error?/1`.
  """
  @spec resolver_error?(term()) :: boolean()
  def resolver_error?(reason)
      when reason in [
             :not_found,
             :circuit_open,
             :unexpected_status,
             :malformed_response,
             :transport_error,
             :timeout
           ],
      do: true

  def resolver_error?(_other), do: false

  @open_library_url "https://openlibrary.org/api/books"
  @open_library_search_url "https://openlibrary.org/search.json"
  @open_library_works_url "https://openlibrary.org/works"
  @google_books_url "https://www.googleapis.com/books/v1/volumes"

  @max_editions_per_work 50

  @race_timeout_ms 8_000

  defp google_books_api_key do
    Application.get_env(:core, :google_books_api_key)
  end

  @doc false
  @spec google_books_url(String.t()) :: String.t()
  def google_books_url(params) do
    base = "#{@google_books_url}?#{params}"

    case google_books_api_key() do
      nil -> base
      key -> "#{base}&key=#{key}"
    end
  end

  @open_library_fuse :open_library_fuse
  @google_books_fuse :google_books_fuse

  @doc """
      Resolves an ISBN to book metadata: check `ISBNResolverCache` (positive
      24h, negative 1h — ISBN→book is immutable), on miss race OpenLibrary and
      Google Books in parallel and take the first success (~300ms off worst case
      vs sequential). Circuit-open responses are NOT cached — the fuse means
      retry later, not memoise.
  """
  @spec resolve(String.t()) :: {:ok, map()} | {:error, error_reason()}
  def resolve(isbn) do
    if cache_enabled?() do
      case ISBNResolverCache.get(isbn) do
        {:ok, cached} ->
          cached

        :miss ->
          result = race_resolve(isbn)
          ISBNResolverCache.put(isbn, result)
          result
      end
    else
      race_resolve(isbn)
    end
  end

  defp cache_enabled? do
    Application.get_env(:core, :isbn_resolver_cache_enabled, true)
  end

  @doc """
  The Google Books cover thumbnail for an ISBN, or `nil`. A direct by-ISBN
  lookup (not `resolve/1`, whose race-first-success can return an Open Library
  record that has no cover and kill the Google Books task that did). Used by the
  cover-corroboration gate, which needs the resolved book's cover to compare.
  """
  @spec cover_by_isbn(String.t()) :: String.t() | nil
  def cover_by_isbn(isbn) when is_binary(isbn) and isbn != "" do
    case fused_google_books_request(google_books_url("q=isbn:#{isbn}&maxResults=1")) do
      {:ok, %{"items" => [item | _]}} -> get_in(item, ["volumeInfo", "imageLinks", "thumbnail"])
      _ -> nil
    end
  end

  def cover_by_isbn(_), do: nil

  @doc """
  Google Books FULL-TEXT candidates for a distinctive transcribed phrase — the
  back-cover blurb rescue's last tier. The phrase is sent quoted so GB matches
  it inside descriptions and body text. Returns up to three `%{title:, author:}`
  maps; every one is a GUESS the caller must verify (title search + cover
  corroboration), never an identification.
  """
  @spec fulltext_candidates(String.t()) :: [%{title: String.t(), author: String.t() | nil}]
  def fulltext_candidates(phrase) when is_binary(phrase) and phrase != "" do
    query = URI.encode_www_form(~s("#{phrase}"))

    case fused_google_books_request(google_books_url("q=#{query}&maxResults=3")) do
      {:ok, %{"items" => items}} when is_list(items) ->
        items |> Enum.map(&fulltext_candidate/1) |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  def fulltext_candidates(_), do: []

  defp fulltext_candidate(item) do
    info = item["volumeInfo"] || %{}
    title = info["title"]
    authors = info |> Map.get("authors", []) |> Enum.join(", ")

    if is_binary(title) and title != "" do
      %{title: title, author: if(authors != "", do: authors, else: nil)}
    end
  end

  defp race_resolve(isbn) do
    ol = Task.async(fn -> resolve_open_library(isbn) end)
    gb = Task.async(fn -> resolve_google_books(isbn) end)
    await_first_success([ol, gb], {:error, :not_found})
  end

  defp await_first_success([], last_error), do: last_error

  defp await_first_success(tasks, last_error) do
    receive do
      {ref, result} when is_reference(ref) ->
        case Enum.find(tasks, &(&1.ref == ref)) do
          nil ->
            await_first_success(tasks, last_error)

          _task ->
            Process.demonitor(ref, [:flush])
            others = Enum.reject(tasks, &(&1.ref == ref))

            case result do
              {:ok, _} = ok ->
                Enum.each(others, &Task.shutdown(&1, :brutal_kill))
                ok

              err ->
                await_first_success(others, err)
            end
        end

      {:DOWN, ref, :process, _pid, _reason} ->
        remaining = Enum.reject(tasks, &(&1.ref == ref))
        await_first_success(remaining, last_error)
    after
      @race_timeout_ms ->
        Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
        last_error
    end
  end

  @doc """
      Searches by title (and optional author) for the first match with an ISBN,
      trying progressively broader query variants (trimmed title, surname-only,
      title-only) to handle cut-off titles. Open Library first, Google Books only
      on a miss per variant (`try_candidate/4`).

      Failure splits on the same axis as `determination/1`:
      `{:error,:not_found}` — every variant answered by both catalogues (a fact
      about the book, safe to negative-cache); `{:error,:unavailable}` — at
      least one lookup never happened (a fact about us; retry may differ, and it
      must NOT be cached — pre-352 outages were cached as "no such book" for an
      hour).

      ⬛ `title` may be nil when `raw_text` carries a read — the bag-of-words
      entry: the query set is built from the raw keywords alone and the scorer
      judges docs against the raw-text tokens. This is how a cover-text read
      with no discernible title line still searches — the framing the measured
      title-selection failures argued for.
  """
  @spec search_by_title(String.t() | nil, String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, String.t(), map()} | {:error, :not_found | :unavailable}
  def search_by_title(title, author \\ nil, raw_text \\ nil, opts \\ []) do
    excluded_isbns = Keyword.get(opts, :excluded_isbns, [])
    excluded_descriptors = Keyword.get(opts, :excluded_book_descriptors, [])

    if excluded_isbns != [] or excluded_descriptors != [] do
      Logger.info(
        "ISBNResolver.search_by_title: title=#{inspect(title)} excluded_isbns=#{inspect(excluded_isbns)} excluded_descriptors=#{inspect(excluded_descriptors)}"
      )
    end

    cond do
      excluded_isbns != [] or excluded_descriptors != [] ->
        do_search_by_title(title, author, raw_text, excluded_isbns, excluded_descriptors)

      title_cache_enabled?() ->
        case TitleSearchCache.get(title, author, raw_text) do
          {:ok, cached} ->
            cached

          :miss ->
            result = do_search_by_title(title, author, raw_text, [], [])
            TitleSearchCache.put(title, author, raw_text, result)
            result
        end

      true ->
        do_search_by_title(title, author, raw_text, [], [])
    end
  end

  defp title_cache_enabled? do
    Application.get_env(:core, :title_search_cache_enabled, true)
  end

  @doc """
      The ordered, deduped `{title, author}` query variants tried for a read —
      progressively broader to handle cut-off titles, subtitles, and bag-of-words
      reads. Pure and side-effect-free; exposed so `mix eval.recall` can measure
      candidate generation against the EXACT production query set rather than a
      divergent reimplementation. `do_search_by_title/5` tries these in order and
      halts on the first accepted hit.
  """
  @spec query_variants(String.t() | nil, String.t() | nil, String.t() | nil) ::
          [{String.t() | nil, String.t() | nil}]
  def query_variants(title, author, raw_text) do
    trimmed_title = trim_last_word(title)
    surname = author_surname(author)
    raw_keywords = normalize_raw_text(raw_text)

    enriched_prefix =
      cond do
        raw_keywords == "" ->
          []

        # Bag-of-words entry: no title line at all. Every title-carrying
        # variant below is dropped by the nil filter, so the raw keywords ARE
        # the search.
        is_nil(title) ->
          [{raw_keywords, surname}]

        true ->
          [
            {title <> " " <> raw_keywords, surname},
            {raw_keywords, surname}
          ]
      end

    main_title = strip_subtitle(title)

    base_candidates = [
      {title, author},
      {title, surname},
      {trimmed_title, author},
      {trimmed_title, surname}
    ]

    subtitle_candidates =
      if main_title do
        [{main_title, author}, {main_title, surname}, {main_title, nil}]
      else
        []
      end

    last_resort = [
      {title, nil},
      {trimmed_title, nil},
      {raw_keywords, nil}
    ]

    # Author-anchored broad search: with a confident author, search the author's
    # whole catalogue with NO title scope. The only way to recall the right book
    # when the title line was misread as the author's OTHER title (the "Either/Or"
    # read of "The Idiot"). Broadest of all, so it is tried LAST — production's
    # halt-on-first-hit only reaches it when every title-scoped variant missed.
    author_anchored =
      [author, surname]
      |> Enum.reject(&blank?/1)
      |> Enum.map(&{nil, &1})

    ([{title, author}] ++
       enriched_prefix ++
       base_candidates ++ subtitle_candidates ++ last_resort ++ author_anchored)
    |> Enum.uniq()
    |> Enum.reject(fn {t, a} -> blank?(t) and blank?(a) end)
  end

  defp do_search_by_title(title, author, raw_text, excluded_isbns, excluded_descriptors) do
    signals = %{title: title, author: author, raw_text: raw_text}

    title
    |> query_variants(author, raw_text)
    |> Enum.reduce_while(:not_found, fn candidate, determination ->
      case try_candidate(candidate, signals, excluded_isbns, excluded_descriptors) do
        {:ok, _isbn, _metadata} = hit -> {:halt, hit}
        :not_found -> {:cont, determination}
        :unavailable -> {:cont, :unavailable}
      end
    end)
    |> search_result()
  end

  defp search_result({:ok, _isbn, _metadata} = hit), do: hit

  defp search_result(:not_found), do: {:error, :not_found}

  defp search_result(:unavailable), do: {:error, :unavailable}

  @doc """
      Every candidate ISBN that title-search GENERATES for a read — the union of
      ISBNs returned across ALL `query_variants/3`, each queried against Open
      Library then Google Books, with NO scoring, pick, exclusion, or early-halt.
      This is the recall surface: `search_by_title/4` can only ever resolve to an
      ISBN in this set, so a miss here bounds everything downstream. Live (hits
      OL/GB); `mix eval.recall` records it to measure recall offline. Each pair is
      `{ISBN-13, catalogue title}`, deduped by ISBN — the title is what lets the
      eval decide recall by the BOOK (title match) rather than a shared ISBN, which
      an author-anchored query can return for the author's OTHER books.

      ⚠️ `ol_candidates/2` and `gb_candidates/2` mirror the URL and field
      set of `do_open_library_title_search/5` and `do_google_books_search/5` on
      purpose — a recall measurement must query exactly what production queries, so
      a change to those must change these.
  """
  @spec candidate_books(String.t() | nil, String.t() | nil, String.t() | nil, keyword()) ::
          [{String.t(), String.t() | nil}]
  def candidate_books(title, author, raw_text, opts \\ []) do
    # `:pause_ms` paces between variants for Open Library's ~3 req/s limit when
    # RECORDING (the probe fires every variant, unlike production's halt-on-first).
    # Defaults to 0 so unit tests and ad-hoc calls run at full speed; a full record
    # run against OL/GB passes a few hundred ms to avoid 429s blowing the fuse.
    pause_ms = Keyword.get(opts, :pause_ms, 0)

    title
    |> query_variants(author, raw_text)
    |> Enum.flat_map(fn {t, a} ->
      books = ol_candidates(t, a) ++ gb_candidates(t, a)
      if pause_ms > 0, do: Process.sleep(pause_ms)
      books
    end)
    |> Enum.map(fn {isbn, book_title} -> {ISBN.canonical_isbn13(isbn), book_title} end)
    |> Enum.reject(fn {isbn, _} -> isbn in [nil, ""] end)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  @doc "Just the candidate ISBNs (the recall surface); see `candidate_books/4` for titles."
  @spec candidate_isbns(String.t() | nil, String.t() | nil, String.t() | nil, keyword()) ::
          [String.t()]
  def candidate_isbns(title, author, raw_text, opts \\ []) do
    title |> candidate_books(author, raw_text, opts) |> Enum.map(&elem(&1, 0))
  end

  @candidate_fetch_attempts 4
  @candidate_backoff_base_ms 400

  # Recover from a transient rate-limit (HTTP 429) or a brief 5xx while recording:
  # retry the request with exponential backoff, bounded so a persistently-failing
  # query is abandoned (→ the empty-body default) rather than hanging the whole run.
  # Recorder-only — `candidate_isbns/4` bursts every variant; production `search`
  # keeps its single attempt plus the circuit breaker, since a per-upload search
  # does not burst and should fail fast to its caller.
  defp fetch_with_backoff(
         url,
         attempts_left \\ @candidate_fetch_attempts,
         delay \\ @candidate_backoff_base_ms
       ) do
    case make_request(url) do
      {:ok, _} = ok ->
        ok

      {:error, _} = err ->
        if attempts_left > 1 do
          Process.sleep(delay)
          fetch_with_backoff(url, attempts_left - 1, delay * 2)
        else
          err
        end
    end
  end

  # Shared query builders: production search and the recall mirror MUST issue the
  # identical URL for a given variant, so both go through these. Either side may
  # be nil/empty — a nil title searches the author's whole catalogue (the
  # author-anchored broad query), a nil author searches the title alone;
  # `query_variants/3` guarantees at least one side is present.
  defp ol_search_params(title, author) do
    [{"title", title}, {"author", author}]
    |> Enum.reject(fn {_k, v} -> blank?(v) end)
    |> Kernel.++([
      {"fields", "key,title,subtitle,isbn,author_name,subject,first_publish_year"},
      {"limit", "5"}
    ])
  end

  defp gb_search_query(title, author) do
    [{"intitle", title}, {"inauthor", author}]
    |> Enum.reject(fn {_f, v} -> blank?(v) end)
    |> Enum.map_join("+", fn {field, value} -> "#{field}:#{URI.encode(value)}" end)
  end

  defp blank?(value), do: is_nil(value) or (is_binary(value) and String.trim(value) == "")

  defp ol_candidates(title, author) do
    case :fuse.ask(@open_library_fuse, :sync) do
      :blown ->
        []

      :ok ->
        url = "#{@open_library_search_url}?#{URI.encode_query(ol_search_params(title, author))}"

        case fetch_with_backoff(url) do
          {:ok, %{"docs" => docs}} when is_list(docs) ->
            Enum.flat_map(docs, &ol_doc_book/1)

          _ ->
            []
        end
    end
  end

  defp ol_doc_book(doc) do
    case build_ol_metadata(doc, [], []) do
      {:ok, isbn, meta} -> [{isbn, meta[:title]}]
      _ -> []
    end
  end

  defp gb_candidates(title, author) do
    case :fuse.ask(@google_books_fuse, :sync) do
      :blown ->
        []

      :ok ->
        url = google_books_url("q=#{gb_search_query(title, author)}&maxResults=5")

        case fetch_with_backoff(url) do
          {:ok, %{"items" => items}} when is_list(items) ->
            Enum.flat_map(items, &gb_item_book/1)

          _ ->
            []
        end
    end
  end

  defp gb_item_book(item) do
    case parse_google_books_search_item(item, [], []) do
      {:ok, isbn, meta} -> [{isbn, meta[:title]}]
      _ -> []
    end
  end

  defp try_candidate({t, a}, signals, excluded_isbns, excluded_descriptors) do
    case open_library_title_search(t, a, signals, excluded_isbns, excluded_descriptors) do
      {:ok, isbn, metadata} ->
        accept_or_exclude(isbn, metadata, excluded_isbns, excluded_descriptors, :not_found)

      {:error, ol_reason} ->
        case google_books_search(t, a, signals, excluded_isbns, excluded_descriptors) do
          {:ok, isbn, metadata} ->
            accept_or_exclude(
              isbn,
              metadata,
              excluded_isbns,
              excluded_descriptors,
              determination(ol_reason)
            )

          {:error, gb_reason} ->
            worse_of(determination(ol_reason), determination(gb_reason))
        end
    end
  end

  defp accept_or_exclude(isbn, metadata, excluded_isbns, excluded_descriptors, on_excluded) do
    cond do
      excluded_isbn?(isbn, excluded_isbns) -> on_excluded
      excluded_descriptor?(metadata, excluded_descriptors) -> on_excluded
      true -> {:ok, isbn, metadata}
    end
  end

  defp worse_of(:unavailable, _other), do: :unavailable
  defp worse_of(_one, :unavailable), do: :unavailable
  defp worse_of(:not_found, :not_found), do: :not_found

  defp excluded_isbn?(_isbn, []), do: false

  defp excluded_isbn?(isbn, excluded_isbns) do
    normalised = normalise_isbn_for_compare(isbn)

    normalised != "" and
      Enum.any?(excluded_isbns, &(normalise_isbn_for_compare(&1) == normalised))
  end

  defp normalise_isbn_for_compare(value) when is_binary(value),
    do: ISBN.canonical_isbn13(value)

  defp normalise_isbn_for_compare(_), do: ""

  defp excluded_descriptor?(_metadata, []), do: false

  defp excluded_descriptor?(metadata, excluded_descriptors) do
    case metadata_descriptor(metadata) do
      "" ->
        false

      descriptor ->
        normalised = normalise_descriptor_for_compare(descriptor)

        Enum.any?(
          excluded_descriptors,
          &(normalise_descriptor_for_compare(&1) == normalised)
        )
    end
  end

  defp metadata_descriptor(%{title: title, author: author})
       when is_binary(title) and title != "" do
    case author do
      bin when is_binary(bin) and bin != "" -> "#{title} by #{bin}"
      _ -> title
    end
  end

  defp metadata_descriptor(_), do: ""

  defp normalise_descriptor_for_compare(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^[:alnum:]\s]/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp normalise_descriptor_for_compare(_), do: ""

  defp strip_subtitle(nil), do: nil

  defp strip_subtitle(title) do
    case Regex.split(~r/\s*[:–—]\s*/, title, parts: 2) do
      [main, _] ->
        stripped = String.trim(main)
        if stripped == "" or stripped == title, do: nil, else: stripped

      _ ->
        nil
    end
  end

  defp trim_last_word(nil), do: nil

  defp trim_last_word(title) do
    case String.split(String.trim(title), " ") do
      [_single] -> nil
      words -> words |> Enum.drop(-1) |> Enum.join(" ")
    end
  end

  defp author_surname(nil), do: nil
  defp author_surname(""), do: nil

  defp author_surname(author) do
    author |> String.split() |> List.last()
  end

  @stop_words ~w(a an the is are was were it its be been being
                 about of in on at to for with by from and or but
                 not no this that these those we you he she they
                 what who how when where which i me my our)

  defp normalize_raw_text(nil), do: ""
  defp normalize_raw_text(""), do: ""

  defp normalize_raw_text(text) do
    text
    |> String.replace(~r/['’]/u, "")
    |> String.upcase()
    |> then(fn t ->
      Regex.replace(~r/\b[A-Z]( [A-Z])+/, t, fn match -> String.replace(match, " ", "") end)
    end)
    |> String.downcase()
    |> String.replace(~r/[^\w\s]/, " ")
    |> String.split()
    |> Enum.reject(&(&1 in @stop_words))
    |> Enum.uniq()
    |> Enum.join(" ")
  end

  defp open_library_title_search(title, author, signals, excluded_isbns, excluded_descriptors) do
    case :fuse.ask(@open_library_fuse, :sync) do
      :blown ->
        {:error, :circuit_open}

      :ok ->
        do_open_library_title_search(title, author, signals, excluded_isbns, excluded_descriptors)
    end
  end

  defp do_open_library_title_search(title, author, signals, excluded_isbns, excluded_descriptors) do
    url = "#{@open_library_search_url}?#{URI.encode_query(ol_search_params(title, author))}"

    case make_request(url) do
      {:ok, %{"docs" => docs}} when is_list(docs) ->
        docs
        |> Enum.map(&build_ol_metadata(&1, excluded_isbns, excluded_descriptors))
        |> Enum.reject(&is_nil/1)
        |> pick_best_candidate(:open_library, signals)

      {:error, reason} ->
        Stacks.CircuitBreakers.melt(@open_library_fuse)
        {:error, reason}

      _ ->
        {:error, :not_found}
    end
  end

  defp build_ol_metadata(doc, excluded_isbns, excluded_descriptors) do
    isbns = Map.get(doc, "isbn", [])

    isbn =
      Enum.find(isbns, &(String.length(&1) == 13)) ||
        Enum.find(isbns, &(String.length(&1) == 10))

    if isbn do
      author_str = doc |> Map.get("author_name", []) |> Enum.join(", ")

      metadata = %{
        title: doc["title"],
        subtitle: doc["subtitle"],
        author: if(author_str != "", do: author_str, else: nil),
        subjects: doc |> Map.get("subject", []) |> Enum.take(5),
        publication_year: doc["first_publish_year"],
        cover_image_url: ol_search_cover_url(doc),
        source: :open_library
      }

      apply_ol_exclusion(:open_library, isbn, metadata, excluded_isbns, excluded_descriptors)
    else
      nil
    end
  end

  defp google_books_search(title, author, signals, excluded_isbns, excluded_descriptors) do
    case :fuse.ask(@google_books_fuse, :sync) do
      :blown ->
        {:error, :circuit_open}

      :ok ->
        do_google_books_search(title, author, signals, excluded_isbns, excluded_descriptors)
    end
  end

  defp do_google_books_search(title, author, signals, excluded_isbns, excluded_descriptors) do
    url = google_books_url("q=#{gb_search_query(title, author)}&maxResults=5")

    case make_request(url) do
      {:ok, %{"items" => items}} when is_list(items) ->
        items
        |> Enum.map(&parse_google_books_search_item(&1, excluded_isbns, excluded_descriptors))
        |> Enum.reject(&is_nil/1)
        |> pick_best_candidate(:google_books, signals)

      {:error, reason} ->
        Stacks.CircuitBreakers.melt(@google_books_fuse)
        {:error, reason}

      _ ->
        {:error, :not_found}
    end
  end

  defp parse_google_books_search_item(item, excluded_isbns, excluded_descriptors) do
    info = item["volumeInfo"] || %{}

    isbn =
      (info["industryIdentifiers"] || [])
      |> Enum.find_value(fn
        %{"type" => "ISBN_13", "identifier" => id} -> id
        %{"type" => "ISBN_10", "identifier" => id} -> id
        _ -> nil
      end)

    if isbn do
      authors = info |> Map.get("authors", []) |> Enum.join(", ")

      metadata = %{
        title: info["title"],
        subtitle: info["subtitle"],
        author: authors,
        description: info["description"],
        cover_image_url: get_in(info, ["imageLinks", "thumbnail"]),
        publisher: info["publisher"],
        publication_year: parse_year(info["publishedDate"]),
        page_count: info["pageCount"],
        subjects: info["categories"] || [],
        google_books_id: item["id"],
        source: :google_books
      }

      apply_ol_exclusion(:google_books, isbn, metadata, excluded_isbns, excluded_descriptors)
    else
      nil
    end
  end

  defp apply_ol_exclusion(source, isbn, metadata, excluded_isbns, excluded_descriptors) do
    has_exclusions? = excluded_isbns != [] or excluded_descriptors != []

    cond do
      excluded_isbn?(isbn, excluded_isbns) ->
        if has_exclusions?, do: log_resolver_skip(source, isbn, metadata, :excluded_isbn)
        nil

      excluded_descriptor?(metadata, excluded_descriptors) ->
        if has_exclusions?, do: log_resolver_skip(source, isbn, metadata, :excluded_descriptor)
        nil

      true ->
        if has_exclusions?, do: log_resolver_accept(source, isbn, metadata)
        {:ok, isbn, metadata}
    end
  end

  defp log_resolver_skip(source, isbn, metadata, reason) do
    Logger.info(
      "ISBNResolver.#{source}: skip isbn=#{isbn} title=#{inspect(metadata.title)} author=#{inspect(metadata.author)} reason=#{reason}"
    )
  end

  defp log_resolver_accept(source, isbn, metadata) do
    Logger.info(
      "ISBNResolver.#{source}: ACCEPT isbn=#{isbn} title=#{inspect(metadata.title)} author=#{inspect(metadata.author)}"
    )
  end

  defp pick_best_candidate(candidates, source, signals) do
    pairs = Enum.map(candidates, fn {:ok, isbn, meta} -> {isbn, meta} end)

    case CandidateScorer.pick_best(pairs, signals) do
      :empty ->
        {:error, :not_found}

      {:ok, {_score, isbn, meta} = best, runner_up} ->
        if length(pairs) > 1, do: log_scored_decision(source, length(pairs), best, runner_up)
        {:ok, isbn, meta}

      {:floored, best, runner_up} ->
        if length(pairs) > 1, do: log_scored_decision(source, length(pairs), best, runner_up)
        log_floored_decision(source, length(pairs), best)
        {:error, :not_found}
    end
  end

  defp log_floored_decision(source, count, {score, isbn, meta}) do
    Logger.info(
      "ISBNResolver.#{source}: floored best of #{count} candidate(s); best=#{isbn} " <>
        "title=#{inspect(meta.title)} score=#{Float.round(score, 2)} < " <>
        "floor=#{CandidateScorer.default_floor()}, no author corroboration — treating as no match"
    )
  end

  defp log_scored_decision(source, count, {best_score, best_isbn, best_meta}, runner_up) do
    runner_up_str =
      case runner_up do
        {score, isbn, meta} ->
          " runner_up=#{isbn} title=#{inspect(meta.title)} score=#{Float.round(score, 2)}"

        nil ->
          ""
      end

    Logger.info(
      "ISBNResolver.#{source}: scored #{count} candidates; best=#{best_isbn} " <>
        "title=#{inspect(best_meta.title)} score=#{Float.round(best_score, 2)};#{runner_up_str}"
    )
  end

  @doc """
      ISBN-13s of the other editions of an Open Library **work** — what lets a
      price lookup find the copy a shop actually stocks. Lives here (not a
      worker) to reuse this module's OL fuse and injectable HTTP client rather
      than opening a second egress to the same upstream. Deduplicated, capped at
      `#{@max_editions_per_work}`; ISBN-10s dropped (the hard gate speaks 13s).
      `{:error,:circuit_open}` distinguishes "no editions" from "could not ask".
  """
  @spec editions_for_work(String.t()) :: {:ok, [String.t()]} | {:error, error_reason()}
  def editions_for_work(work_id) when is_binary(work_id) and work_id != "" do
    case :fuse.ask(@open_library_fuse, :sync) do
      :ok -> do_editions_request(work_id)
      :blown -> {:error, :circuit_open}
    end
  end

  def editions_for_work(_work_id), do: {:error, :not_found}

  defp do_editions_request(work_id) do
    url = "#{@open_library_works_url}/#{work_id}/editions.json?limit=#{@max_editions_per_work}"

    case make_request(url) do
      {:ok, body} ->
        {:ok, parse_edition_isbns(body)}

      {:error, reason} ->
        Stacks.CircuitBreakers.melt(@open_library_fuse)
        {:error, reason}
    end
  end

  defp parse_edition_isbns(%{"entries" => entries}) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      entry when is_map(entry) -> entry |> Map.get("isbn_13") |> list_or_empty()
      _ -> []
    end)
    |> Enum.map(&String.replace(&1, ~r/[^0-9Xx]/, ""))
    |> Enum.filter(&(String.length(&1) == 13))
    |> Enum.uniq()
    |> Enum.take(@max_editions_per_work)
  end

  defp parse_edition_isbns(_), do: []

  defp resolve_open_library(isbn) do
    case :fuse.ask(@open_library_fuse, :sync) do
      :ok -> do_open_library_request(isbn)
      :blown -> {:error, :circuit_open}
    end
  end

  defp do_open_library_request(isbn) do
    url = "#{@open_library_url}?bibkeys=ISBN:#{isbn}&format=json&jscmd=data"

    case make_request(url) do
      {:ok, body} ->
        parse_open_library(body, isbn)

      {:error, reason} ->
        Stacks.CircuitBreakers.melt(@open_library_fuse)
        {:error, reason}
    end
  end

  defp resolve_google_books(isbn) do
    case fused_google_books_request(google_books_url("q=isbn:#{isbn}")) do
      {:ok, body} -> parse_google_books(body)
      {:error, reason} -> {:error, reason}
    end
  end

  # ⚖️ EVERY Google Books call goes through the one fuse. `cover_by_isbn/1` and
  # `fulltext_candidates/1` used to call `make_request/1` bare — no fuse check,
  # no melt — so on a quota-dead day (GB answers 429 for every call until the
  # daily reset) each cover-gate candidate and each blurb rescue still paid a
  # full doomed round trip per call, serially, inside the upload path, while
  # the resolve path around them was already fast-failing. The multi-source
  # cover list (metadata → GB → keyless covers.openlibrary.org) makes the
  # fast-fail safe: a blown fuse just hands the next source the turn.
  defp fused_google_books_request(url) do
    case :fuse.ask(@google_books_fuse, :sync) do
      :ok ->
        case make_request(url) do
          {:ok, body} ->
            {:ok, body}

          {:error, reason} ->
            Stacks.CircuitBreakers.melt(@google_books_fuse)
            {:error, reason}
        end

      :blown ->
        {:error, :circuit_open}
    end
  end

  defp make_request(url) do
    Application.get_env(:core, :isbn_http_client, Stacks.Books.HttpClient).get(url)
  end

  defp parse_open_library(data, isbn) when is_map(data) and map_size(data) > 0 do
    case Map.get(data, "ISBN:#{isbn}") do
      nil -> {:error, :not_found}
      book_data -> {:ok, build_open_library_metadata(book_data)}
    end
  end

  defp parse_open_library(_, _), do: {:error, :not_found}

  defp build_open_library_metadata(book_data) do
    ol_key = book_data["key"]

    %{
      title: book_data["title"],
      author: ol_authors(book_data),
      description: ol_description(book_data),
      cover_image_url: get_in(book_data, ["cover", "large"]),
      publisher: ol_publisher(book_data),
      publication_year: parse_year(book_data["publish_date"]),
      page_count: book_data["number_of_pages"],
      subjects: extract_subjects(book_data["subjects"]),
      open_library_id: ol_key,
      open_library_work_id: ol_work_id(book_data, ol_key),
      source: :open_library
    }
  end

  defp ol_authors(book_data) do
    book_data
    |> Map.get("authors")
    |> list_or_empty()
    |> Enum.map_join(", ", &(&1["name"] || ""))
  end

  defp ol_publisher(book_data) do
    book_data
    |> Map.get("publishers")
    |> list_or_empty()
    |> List.first()
    |> then(&if(is_map(&1), do: &1["name"], else: &1))
  end

  defp ol_description(book_data) do
    case list_or_empty(Map.get(book_data, "excerpts")) do
      [%{"text" => text} | _] -> text
      _ -> nil
    end
  end

  defp ol_work_id(book_data, ol_key) do
    work_key =
      book_data
      |> Map.get("works")
      |> list_or_empty()
      |> List.first()
      |> then(fn
        %{"key" => k} -> k
        _ -> nil
      end)

    derive_work_id(work_key, ol_key)
  end

  defp derive_work_id(work_key, _ol_key) when is_binary(work_key),
    do: work_key |> String.split("/") |> List.last()

  defp derive_work_id(_work_key, ol_key) when is_binary(ol_key) do
    if String.contains?(ol_key, "/works/"),
      do: ol_key |> String.split("/") |> List.last(),
      else: nil
  end

  defp derive_work_id(_work_key, _ol_key), do: nil

  defp list_or_empty(value) when is_list(value), do: value
  defp list_or_empty(_), do: []

  defp parse_google_books(%{"items" => [item | _]}) do
    info = item["volumeInfo"] || %{}

    authors =
      info
      |> Map.get("authors", [])
      |> Enum.join(", ")

    {:ok,
     %{
       title: info["title"],
       author: authors,
       description: info["description"],
       cover_image_url: get_in(info, ["imageLinks", "thumbnail"]),
       publisher: info["publisher"],
       publication_year: parse_year(info["publishedDate"]),
       page_count: info["pageCount"],
       subjects: info["categories"] || [],
       google_books_id: item["id"],
       source: :google_books
     }}
  end

  defp parse_google_books(_), do: {:error, :not_found}

  # OL search docs expose a numeric cover id (`cover_i`) when the work has a
  # cover; the search builder above would otherwise drop it, leaving a
  # title-resolved candidate with no cover for the corroboration gate to judge.
  defp ol_search_cover_url(%{"cover_i" => id}) when is_integer(id),
    do: "https://covers.openlibrary.org/b/id/#{id}-L.jpg"

  defp ol_search_cover_url(_), do: nil

  defp parse_year(nil), do: nil

  defp parse_year(date_string) when is_binary(date_string) do
    case Integer.parse(String.slice(date_string, 0, 4)) do
      {year, _} -> year
      :error -> nil
    end
  end

  defp extract_subjects(nil), do: []

  defp extract_subjects(subjects) when is_list(subjects) do
    Enum.map(subjects, fn
      subject when is_binary(subject) -> subject
      subject when is_map(subject) -> subject["name"] || ""
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
  end
end
