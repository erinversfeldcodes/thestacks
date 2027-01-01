defmodule Stacks.Books.ISBNResolverTest do
  # async: false — `capture_resolver_log/1` temporarily raises the GLOBAL
  # Logger level to :info (test.exs pins it at :warning) so the resolver's
  # Logger.info diagnostics reach capture_log. That toggle is process-global:
  # run async, two concurrent capture_resolver_log calls race and one test's
  # `after` restores :warning mid-capture in another, dropping its expected
  # log line (observed: the "floored" plausibility-floor assertion flaking on
  # `log == ""`). Serialising this module removes the race.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Stacks.Books.{ISBNResolver, MockHttpClient, TitleSearchCache}

  setup do
    :fuse.reset(:open_library_fuse)
    :fuse.reset(:google_books_fuse)
    :ok
  end

  defp ol_book_data(opts \\ []) do
    %{
      "title" => opts[:title] || "The Great Gatsby",
      "authors" => [%{"name" => opts[:author] || "F. Scott Fitzgerald"}],
      "publish_date" => opts[:publish_date] || "1925",
      "number_of_pages" => opts[:pages] || 180,
      "subjects" => opts[:subjects] || ["American fiction", %{"name" => "Jazz Age"}],
      "key" => "/books/OL7353617M"
    }
  end

  defp google_item(opts \\ []) do
    %{
      "id" => "abc123",
      "volumeInfo" => %{
        "title" => opts[:title] || "The Great Gatsby",
        "authors" => [opts[:author] || "F. Scott Fitzgerald"],
        "publishedDate" => opts[:published_date] || "1925-04-10",
        "pageCount" => opts[:pages] || 180,
        "description" => opts[:description] || "A novel.",
        "categories" => opts[:categories] || ["Fiction"],
        "publisher" => opts[:publisher] || "Scribner",
        "imageLinks" => %{"thumbnail" => "http://books.google.com/cover.jpg"},
        "industryIdentifiers" =>
          opts[:identifiers] ||
            [
              %{"type" => "ISBN_13", "identifier" => "9780743273565"},
              %{"type" => "ISBN_10", "identifier" => "0743273567"}
            ]
      }
    }
  end

  describe "cover_by_isbn/1" do
    test "returns the Google Books thumbnail for the ISBN" do
      MockHttpClient.put_response(
        "googleapis.com",
        {:ok,
         %{"items" => [%{"volumeInfo" => %{"imageLinks" => %{"thumbnail" => "http://gb/c.jpg"}}}]}}
      )

      assert ISBNResolver.cover_by_isbn("9780743273565") == "http://gb/c.jpg"
    end

    test "returns nil when Google Books has no item for the ISBN" do
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})
      assert ISBNResolver.cover_by_isbn("9780000000000") == nil
    end

    test "returns nil for a blank ISBN without a request" do
      assert ISBNResolver.cover_by_isbn("") == nil
    end
  end

  defp ol_search_doc(opts \\ []) do
    doc = %{
      "isbn" => opts[:isbn] || ["9780743273565"],
      "title" => opts[:title] || "The Great Gatsby",
      "author_name" => opts[:author_name] || ["F. Scott Fitzgerald"],
      "subject" => opts[:subject] || ["American fiction"],
      "first_publish_year" => opts[:year] || 1925
    }

    case opts[:subtitle] do
      nil -> doc
      subtitle -> Map.put(doc, "subtitle", subtitle)
    end
  end

  defp crystal_city_docs do
    [
      ol_search_doc(
        title: "The Crystal City",
        author_name: ["Orson Scott Card"],
        isbn: ["9781429964500"],
        subject: [
          "Alvin Maker (Fictitious character)",
          "Fiction",
          "Magic",
          "Frontier and pioneer life",
          "Fiction, fantasy, general",
          "Alvin Maker"
        ]
      ),
      ol_search_doc(
        title: "The Crystal City",
        author_name: ["Janice Tarantino"],
        isbn: ["9780505521453"],
        subject: []
      ),
      ol_search_doc(
        title: "The train to Crystal City",
        author_name: ["Jan Jarboe Russell"],
        isbn: ["9781451693669"],
        subject: [
          "Concentration camps",
          "German Americans",
          "World War, 1939-1945",
          "Crystal City Internment Camp (Crystal City, Tex.)",
          "Evacuation of civilians",
          "Forced repatriation"
        ],
        year: 2015
      ),
      ol_search_doc(
        title: "The crystal city",
        author_name: ["Paschal] [Grousset"],
        isbn: []
      ),
      ol_search_doc(
        title: "The crystal city",
        author_name: ["Nancy Etchemendy"],
        isbn: ["9780590354653"],
        subject: ["Science fiction", "Children's fiction"]
      )
    ]
  end

  defp collect_request_urls(acc \\ []) do
    receive do
      {MockHttpClient, :request, url} -> collect_request_urls([url | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The resolver's decision diagnostics are Logger.info, but test.exs
  # pins the primary Logger level at :warning and capture_log's :level
  # option does NOT raise the primary level — info events would never
  # reach the capture handler. Temporarily raise the primary level for
  # the duration of the capture. Concurrent async tests may log more
  # verbosely during the window, which is harmless (no other test
  # asserts on captured logs).
  defp capture_resolver_log(fun) do
    previous_level = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log(fun)
    after
      Logger.configure(level: previous_level)
    end
  end

  describe "resolve/1 — Open Library" do
    test "returns {:ok, metadata} when Open Library has the ISBN" do
      isbn = "9780743273565"

      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok, %{"ISBN:#{isbn}" => ol_book_data()}}
      )

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.title == "The Great Gatsby"
      assert meta.author == "F. Scott Fitzgerald"
      assert meta.publication_year == 1925
      assert meta.source == :open_library
    end

    test "extracts page count and open_library_id" do
      isbn = "9780743273565"

      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok, %{"ISBN:#{isbn}" => ol_book_data(pages: 200)}}
      )

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.page_count == 200
      assert meta.open_library_id == "/books/OL7353617M"
    end

    test "extracts binary subjects" do
      isbn = "9780743273565"

      data =
        ol_book_data(subjects: ["American fiction", "Classic literature"])

      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{"ISBN:#{isbn}" => data}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert "American fiction" in meta.subjects
    end

    test "extracts map subjects via name key" do
      isbn = "9780743273565"

      data =
        ol_book_data(subjects: [%{"name" => "Jazz Age"}, %{"name" => "New York"}])

      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{"ISBN:#{isbn}" => data}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert "Jazz Age" in meta.subjects
    end

    test "ignores subject entries with unknown format" do
      isbn = "9780743273565"
      data = ol_book_data(subjects: [42, nil, "valid"])
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{"ISBN:#{isbn}" => data}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.subjects == ["valid"]
    end

    test "returns {:error, :not_found} when ISBN key not in body" do
      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok, %{"ISBN:0000000000000" => ol_book_data()}}
      )

      assert {:error, :not_found} = ISBNResolver.resolve("9780743273565")
    end

    test "returns {:error, :not_found} when body is empty map" do
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} = ISBNResolver.resolve("9780743273565")
    end

    test "parse_year handles nil publish_date" do
      isbn = "9780743273565"
      data = Map.put(ol_book_data(), "publish_date", nil)
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{"ISBN:#{isbn}" => data}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.publication_year == nil
    end

    test "parse_year handles non-numeric date string" do
      isbn = "9780743273565"
      data = Map.put(ol_book_data(), "publish_date", "Unknown")
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{"ISBN:#{isbn}" => data}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.publication_year == nil
    end
  end

  describe "resolve/1 — Google Books fallback" do
    test "falls back to Google Books when Open Library returns empty" do
      isbn = "9780743273565"
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [google_item()]}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.title == "The Great Gatsby"
      assert meta.source == :google_books
    end

    test "falls back to Google Books when Open Library HTTP request fails" do
      isbn = "9780743273565"
      MockHttpClient.put_response("openlibrary.org/api/books", {:error, :timeout})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [google_item()]}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.source == :google_books
    end

    test "Google Books returns ISBN_10 when no ISBN_13" do
      isbn = "0743273567"

      item =
        google_item(identifiers: [%{"type" => "ISBN_10", "identifier" => "0743273567"}])

      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [item]}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.source == :google_books
    end

    test "resolve succeeds even when response has no industryIdentifiers (ISBN already known)" do
      isbn = "9780743273565"
      item = google_item(identifiers: [])
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [item]}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.source == :google_books
    end

    test "returns {:error, :not_found} when Google Books returns no items" do
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"totalItems" => 0}})

      assert {:error, :not_found} = ISBNResolver.resolve("9780743273565")
    end

    test "Google Books extracts cover_image_url, publisher, google_books_id" do
      isbn = "9780743273565"
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [google_item()]}})

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.cover_image_url == "http://books.google.com/cover.jpg"
      assert meta.publisher == "Scribner"
      assert meta.google_books_id == "abc123"
    end

    test "parse_year handles full ISO date from Google Books" do
      isbn = "9780743273565"
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})

      MockHttpClient.put_response(
        "googleapis.com",
        {:ok, %{"items" => [google_item(published_date: "2004-09-30")]}}
      )

      assert {:ok, meta} = ISBNResolver.resolve(isbn)
      assert meta.publication_year == 2004
    end
  end

  describe "search_by_title/4 — bag-of-words (nil title, raw_text only)" do
    test "a raw-text read with no title line still searches and resolves" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, "9780743273565", meta} =
               ISBNResolver.search_by_title(nil, nil, "the great gatsby f scott fitzgerald")

      assert meta.source == :open_library
    end

    test "nothing read means nothing searched — no fabricated query" do
      # No HTTP fixture on purpose: a query issued here would surface as the
      # mock's unexpected-call failure, so :not_found proves no lookup ran.
      assert {:error, :not_found} = ISBNResolver.search_by_title(nil, nil, nil)
      assert {:error, :not_found} = ISBNResolver.search_by_title(nil, "An Author", "")
    end
  end

  describe "search_by_title/3 — Open Library" do
    test "returns {:ok, isbn, metadata} when OL search finds a match" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, isbn, meta} = ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
      assert isbn == "9780743273565"
      assert meta.source == :open_library
    end

    test "prefers ISBN-13 over ISBN-10 in search results" do
      doc = ol_search_doc(isbn: ["0743273567", "9780743273565"])
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => [doc]}})

      assert {:ok, "9780743273565", _meta} = ISBNResolver.search_by_title("Gatsby")
    end

    test "uses ISBN-10 when no ISBN-13 available" do
      doc = ol_search_doc(isbn: ["0743273567"])
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => [doc]}})

      assert {:ok, "0743273567", _meta} = ISBNResolver.search_by_title("Gatsby")
    end

    test "skips docs without any ISBN" do
      no_isbn = Map.delete(ol_search_doc(), "isbn")
      with_isbn = ol_search_doc(isbn: ["9780743273565"])

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [no_isbn, with_isbn]}}
      )

      assert {:ok, "9780743273565", _meta} = ISBNResolver.search_by_title("Gatsby")
    end

    test "returns nil author when author_name is empty" do
      doc = Map.put(ol_search_doc(), "author_name", [])
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => [doc]}})

      assert {:ok, _, meta} = ISBNResolver.search_by_title("Gatsby")
      assert meta.author == nil
    end

    test "returns {:error, :not_found} when docs list is empty" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} = ISBNResolver.search_by_title("ZZZNoMatch")
    end
  end

  describe "search_by_title/3 — Google Books fallback" do
    test "falls back to Google Books when OL search fails" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [google_item()]}})

      assert {:ok, "9780743273565", meta} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")

      assert meta.source == :google_books
    end

    test "returns {:error, :not_found} when both OL and GB fail" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} = ISBNResolver.search_by_title("ZZZNoMatch")
    end

    test "returns {:error, :not_found} when Google Books item has no industryIdentifiers" do
      item = google_item(identifiers: [])
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [item]}})

      assert {:error, :not_found} = ISBNResolver.search_by_title("Gatsby")
    end
  end

  describe "search_by_title/4 — an outage is not an absence" do
    test "a transport failure is :unavailable, not :not_found" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:error, :transport_error})
      MockHttpClient.put_response("googleapis.com", {:error, :transport_error})

      assert {:error, :unavailable} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
    end

    test "a 5xx from both catalogues is :unavailable" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:error, :unexpected_status})
      MockHttpClient.put_response("googleapis.com", {:error, :unexpected_status})

      assert {:error, :unavailable} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
    end

    test "a blown fuse on both catalogues is :unavailable" do
      Enum.each(1..10, fn _ ->
        :fuse.melt(:open_library_fuse)
        :fuse.melt(:google_books_fuse)
      end)

      assert :blown = :fuse.ask(:open_library_fuse, :sync)
      assert :blown = :fuse.ask(:google_books_fuse, :sync)

      assert {:error, :unavailable} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
    end

    test "Open Library down + a clean Google Books miss is still :unavailable" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:error, :timeout})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      assert {:error, :unavailable} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
    end

    test "a clean Open Library miss + Google Books down is :unavailable" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:error, :unexpected_status})

      assert {:error, :unavailable} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
    end

    test "both catalogues answering with no results is still :not_found" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      assert {:error, :not_found} = ISBNResolver.search_by_title("ZZZNoSuchBook", "Nobody")
    end
  end

  describe "search_by_title/4 — an outage is never cached as an absence" do
    setup do
      original = Application.get_env(:core, :title_search_cache_enabled)
      Application.put_env(:core, :title_search_cache_enabled, true)
      TitleSearchCache.invalidate_all()

      on_exit(fn ->
        Application.put_env(:core, :title_search_cache_enabled, original)
        TitleSearchCache.invalidate_all()
      end)

      :ok
    end

    test "an outage leaves the cache empty and the next reader gets the real book after recovery" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:error, :transport_error})
      MockHttpClient.put_response("googleapis.com", {:error, :transport_error})

      assert {:error, :unavailable} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")

      assert :miss == TitleSearchCache.get("The Great Gatsby", "Fitzgerald", nil),
             "the outage was negative-cached: a transient provider failure is " <>
               "now a durable claim that the book does not exist"

      :fuse.reset(:open_library_fuse)
      :fuse.reset(:google_books_fuse)
      MockHttpClient.clear()

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, "9780743273565", meta} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")

      assert meta.source == :open_library
    end

    test "a genuine :not_found is still cached and served from the cache" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      assert {:error, :not_found} = ISBNResolver.search_by_title("ZZZNoSuchBook", "Nobody")

      assert {:ok, {:error, :not_found}} =
               TitleSearchCache.get("ZZZNoSuchBook", "Nobody", nil)

      MockHttpClient.clear()
      MockHttpClient.put_response("openlibrary.org/search.json", {:error, :transport_error})
      MockHttpClient.put_response("googleapis.com", {:error, :transport_error})

      assert {:error, :not_found} = ISBNResolver.search_by_title("ZZZNoSuchBook", "Nobody")
    end

    test "a positive result is still cached" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, "9780743273565", _} = ISBNResolver.search_by_title("The Great Gatsby", "Fitz")

      assert {:ok, {:ok, "9780743273565", _}} =
               TitleSearchCache.get("The Great Gatsby", "Fitz", nil)
    end
  end

  describe "search_by_title — sequential OL-first, GB fallback-only" do
    test "Google Books is never consulted when Open Library hits" do
      MockHttpClient.capture_requests()

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [google_item()]}})

      assert {:ok, _, meta} = ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
      assert meta.source == :open_library

      urls = collect_request_urls()
      assert Enum.any?(urls, &String.contains?(&1, "openlibrary.org"))
      refute Enum.any?(urls, &String.contains?(&1, "googleapis.com"))
    end

    test "Google Books is consulted after Open Library misses, in OL→GB order" do
      MockHttpClient.capture_requests()
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [google_item()]}})

      assert {:ok, _, meta} = ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")
      assert meta.source == :google_books

      assert [first, second] = collect_request_urls()
      assert first =~ "openlibrary.org"
      assert second =~ "googleapis.com"
    end
  end

  describe "search_by_title/3 — candidate generation" do
    test "with nil author still searches" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, _, _} = ISBNResolver.search_by_title("The Great Gatsby", nil)
    end

    test "strips subtitle from title for additional candidates" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, _, _} =
               ISBNResolver.search_by_title("The Great Gatsby: A Novel", "Fitzgerald")
    end

    test "with single-word title does not generate trimmed candidates" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, _, _} = ISBNResolver.search_by_title("Gatsby")
    end

    test "with raw_text generates enriched candidates first" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(title: "The Crystal City")]}}
      )

      assert {:ok, _, _} =
               ISBNResolver.search_by_title(
                 "The Crystal C",
                 "Johnson",
                 "F D R train crystal city 1942"
               )
    end

    test "with nil raw_text skips enriched prefix" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, _, _} = ISBNResolver.search_by_title("Gatsby", "Fitzgerald", nil)
    end
  end

  describe "normalize_raw_text via search_by_title" do
    test "joins space-separated acronym letters like F D R → fdr" do
      MockHttpClient.capture_requests()
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      MockHttpClient.put_response(
        "fdr",
        {:ok, %{"docs" => [ol_search_doc(title: "Train to Crystal City")]}}
      )

      assert {:ok, _, _} = ISBNResolver.search_by_title("Train to Crystal City", nil, "F D R")

      urls = collect_request_urls()
      assert Enum.any?(urls, &String.contains?(&1, "fdr"))
    end

    test "possessive apostrophes never produce orphan-letter gluing (scrystal bug)" do
      MockHttpClient.capture_requests()
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title(
                 "The Tramp's Crystal City",
                 nil,
                 "THE TRAMP'S CRYSTAL CITY"
               )

      urls = collect_request_urls()
      enriched = Enum.filter(urls, &String.contains?(&1, "tramps"))

      assert enriched != [], "expected enriched queries containing the 'tramps' keyword"
      refute Enum.any?(urls, &String.contains?(&1, "scrystal"))
    end

    test "empty string raw_text skips enriched prefix" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(title: "Gatsby")]}}
      )

      assert {:ok, _, _} = ISBNResolver.search_by_title("Gatsby", nil, "")
    end
  end

  describe "search_by_title/4 — candidate scoring" do
    test "picks the best-scoring doc, not the first, when OL ranks the wrong book on top" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => crystal_city_docs()}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:ok, "9781451693669", meta} =
               ISBNResolver.search_by_title(
                 "The Crystal City: The Tragedy of America's First Internment Camp",
                 "Doris Akers",
                 "THE CRYSTAL CI IT IS ABOUT F DRS"
               )

      assert meta.title == "The train to Crystal City"
      assert meta.subtitle == nil
      assert meta.author == "Jan Jarboe Russell"
      assert "Crystal City Internment Camp (Crystal City, Tex.)" in meta.subjects
    end

    test "scoring composes with exclusion: excluded docs are not scored" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => crystal_city_docs()}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:ok, isbn, _meta} =
               ISBNResolver.search_by_title(
                 "The Crystal City: The Tragedy of America's First Internment Camp",
                 "Doris Akers",
                 "THE CRYSTAL CI IT IS ABOUT F DRS",
                 excluded_isbns: ["9781451693669"]
               )

      assert isbn != "9781451693669"
    end

    test "single-doc responses behave exactly as before" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, "9780743273565", meta} =
               ISBNResolver.search_by_title("The Great Gatsby", "Fitzgerald")

      assert meta.title == "The Great Gatsby"
      assert meta.source == :open_library
    end

    test "Google Books scoring carries subtitle and picks the best item" do
      wrong = google_item(title: "The Crystal City", author: "Orson Scott Card")

      right =
        google_item(
          title: "The Train to Crystal City",
          author: "Jan Jarboe Russell",
          identifiers: [%{"type" => "ISBN_13", "identifier" => "9781451693669"}]
        )

      right =
        put_in(
          right,
          ["volumeInfo", "subtitle"],
          "FDR's Secret Internment Camp and America's Only Family " <>
            "Internment Camp During World War II"
        )

      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [wrong, right]}})

      assert {:ok, "9781451693669", meta} =
               ISBNResolver.search_by_title(
                 "The Crystal City: The Tragedy of America's First Internment Camp",
                 "Doris Akers",
                 "THE CRYSTAL CI IT IS ABOUT F DRS"
               )

      assert meta.subtitle =~ "FDR's"
      assert meta.source == :google_books
    end

    test "a derivative 'Study Guide' edition loses to the real work (Klara case)" do
      real =
        google_item(
          title: "Klara and the Sun",
          author: "Kazuo Ishiguro",
          categories: ["Fiction"],
          identifiers: [%{"type" => "ISBN_13", "identifier" => "9780571364879"}]
        )

      derivative =
        google_item(
          title: "Study Guide: Klara and the Sun by Kazuo Ishiguro",
          author: "Kazuo Ishiguro",
          categories: ["Study Aids"],
          identifiers: [%{"type" => "ISBN_13", "identifier" => "9798767950103"}]
        )

      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})

      MockHttpClient.put_response(
        "googleapis.com",
        {:ok, %{"items" => [derivative, real]}}
      )

      assert {:ok, "9780571364879", meta} =
               ISBNResolver.search_by_title(
                 "Klara and the Sun",
                 "Kazuo Ishiguro",
                 "KLARA AND THE SUN KAZUO ISHIGURO"
               )

      assert meta.title == "Klara and the Sun"
    end
  end

  defp crystal_ball_item do
    google_item(
      title: "The Crystal Ball a Mystery Story for Girls",
      author: "Roy J. Snell",
      categories: ["Fiction"],
      identifiers: [%{"type" => "ISBN_13", "identifier" => "9781532774393"}]
    )
  end

  describe "search_by_title/4 — plausibility floor" do
    test "a single garbage GB candidate below the floor is rejected as :not_found" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => [crystal_ball_item()]}})

      log =
        capture_resolver_log(fn ->
          assert {:error, :not_found} =
                   ISBNResolver.search_by_title(
                     "The Tramp's Crystal City",
                     nil,
                     "THE TRAMP'S CRYSTAL CITY"
                   )
        end)

      assert log =~ "floored"
      assert log =~ "9781532774393"
    end

    test "multiple garbage candidates all below the floor fall through to :not_found" do
      other_garbage =
        google_item(
          title: "Crystal Growing for Beginners",
          author: "Pat Jones",
          categories: ["Science"],
          identifiers: [%{"type" => "ISBN_13", "identifier" => "9789999999991"}]
        )

      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})

      MockHttpClient.put_response(
        "googleapis.com",
        {:ok, %{"items" => [crystal_ball_item(), other_garbage]}}
      )

      log =
        capture_resolver_log(fn ->
          assert {:error, :not_found} =
                   ISBNResolver.search_by_title(
                     "The Tramp's Crystal City",
                     nil,
                     "THE TRAMP'S CRYSTAL CITY"
                   )
        end)

      assert log =~ "scored 2 candidates"
      assert log =~ "floored"
    end

    # ⚖️ CONTRACT CHANGE (was: waived unconditionally). A zero-affinity
    # author-only acceptance HALTS the query-variant ladder, preempting the
    # cleaner queries that find the right work — measured as "Either/Or"
    # resolving for a read of "The Idiot". Denied, the ladder continues; a
    # single unrelated-title doc set now exhausts to :not_found.
    test "author corroboration alone no longer buys an unrelated title" do
      doc =
        ol_search_doc(
          title: "Completely Different Title",
          author_name: ["Jan Jarboe Russell"],
          isbn: ["9781451693669"],
          subject: []
        )

      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => [doc]}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title("Zork", "Jan Jarboe Russell")
    end

    test "a 3.5-scoring bare-title coincidence stays above the floor (Card case)" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [List.first(crystal_city_docs())]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:ok, "9781429964500", _meta} =
               ISBNResolver.search_by_title(
                 "The Crystal City: The Tragedy of America's First Internment Camp",
                 "Doris Akers",
                 "THE CRYSTAL CI IT IS ABOUT F DRS"
               )
    end
  end

  describe "search_by_title/4 — excluded_isbns" do
    test "skips OL search results whose ISBN matches an excluded entry" do
      excluded = "9781429964500"

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: [excluded])]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title("Crystal City", "Card", nil,
                 excluded_isbns: [excluded]
               )
    end

    test "exclusion match is hyphen/space-insensitive" do
      excluded_with_hyphens = "978-1-4299-6450-0"
      stored_isbn = "9781429964500"

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: [stored_isbn])]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title("Crystal City", "Card", nil,
                 excluded_isbns: [excluded_with_hyphens]
               )
    end

    test "exclusion match is ISBN-10/13-form-insensitive" do
      excluded_isbn13 = "9780312864835"
      doc_isbn10 = "0312864833"

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: [doc_isbn10])]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title("Heartfire", "Card", nil,
                 excluded_isbns: [excluded_isbn13]
               )
    end

    test "exclusion by ISBN-10 also excludes the ISBN-13 form" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: ["9780312864835"])]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title("Heartfire", "Card", nil,
                 excluded_isbns: ["0312864833"]
               )
    end

    test "returns {:error, :not_found} when all candidate variants resolve to excluded ISBNs" do
      excluded = "9780743273565"

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: [excluded])]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      assert {:error, :not_found} =
               ISBNResolver.search_by_title("Gatsby", "Fitzgerald", nil,
                 excluded_isbns: [excluded]
               )
    end

    test "non-excluded ISBN is returned normally even when excluded_isbns is set" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: ["9780743273565"])]}}
      )

      assert {:ok, "9780743273565", _meta} =
               ISBNResolver.search_by_title("Gatsby", "Fitzgerald", nil,
                 excluded_isbns: ["9999999999999"]
               )
    end

    test "empty excluded_isbns list behaves identically to no opts" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, isbn_with, _} =
               ISBNResolver.search_by_title("Gatsby", "Fitzgerald", nil, excluded_isbns: [])

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc()]}}
      )

      assert {:ok, isbn_without, _} = ISBNResolver.search_by_title("Gatsby", "Fitzgerald")
      assert isbn_with == isbn_without
    end
  end

  describe "candidate_isbns/4 (recall probe)" do
    test "unions ISBNs from OL and GB across every query variant, deduped" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: ["9780000000001"])]}}
      )

      MockHttpClient.put_response(
        "googleapis.com",
        {:ok,
         %{
           "items" => [
             google_item(identifiers: [%{"type" => "ISBN_13", "identifier" => "9780000000002"}])
           ]
         }}
      )

      isbns = ISBNResolver.candidate_isbns("A Distinctive Title", "Some Author", nil)

      assert "9780000000001" in isbns
      assert "9780000000002" in isbns
      assert isbns == Enum.uniq(isbns)
    end

    test "returns [] when neither catalogue yields a candidate" do
      MockHttpClient.put_response("openlibrary.org/search.json", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      assert ISBNResolver.candidate_isbns("No Such Book Here", "Nobody", nil) == []
    end

    test "candidate_books/4 carries each candidate's title (so recall is judged by book)" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [ol_search_doc(isbn: ["9780000000001"], title: "A Known Title")]}}
      )

      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      books = ISBNResolver.candidate_books("A Known Title", "An Author", nil)
      assert {"9780000000001", "A Known Title"} in books
    end
  end

  describe "query_variants/3 (author-anchored broad search)" do
    test "emits an author-only variant (nil title) when an author is present" do
      variants = ISBNResolver.query_variants("Either/Or", "Elif Batuman", nil)
      assert {nil, "Elif Batuman"} in variants
    end

    test "emits no nil-title variant when the author is blank" do
      variants = ISBNResolver.query_variants("Some Title", nil, nil)
      refute Enum.any?(variants, fn {t, _a} -> is_nil(t) end)
    end
  end

  describe "cover_by_isbn/1 under a quota-dead Google Books" do
    # The cover gates walk several candidates per upload, and this call used to
    # bypass the :google_books_fuse entirely — so a quota-dead day (GB answers
    # 429 until its daily reset) cost one full doomed round trip per candidate
    # per upload, serially, while the resolve path around it fast-failed. The
    # multi-source cover list (metadata → GB → keyless covers.openlibrary.org)
    # makes the fast-fail safe: nil here just hands the next source the turn.
    test "a blown fuse fast-fails to nil without an HTTP call" do
      MockHttpClient.capture_requests()
      # The standard spec tolerates 5 melts in 60s and blows on the 6th.
      for _ <- 1..6, do: Stacks.CircuitBreakers.melt(:google_books_fuse)

      assert ISBNResolver.cover_by_isbn("9780156001311") == nil
      refute_received {MockHttpClient, :request, _}
    end

    test "repeated failures melt the shared fuse so later lookups stop calling out" do
      MockHttpClient.capture_requests()
      MockHttpClient.put_response("googleapis.com", {:error, :unexpected_status})

      # ⚖️ LOOP UNTIL THE FUSE BLOWS RATHER THAN COUNTING TO SIX. The spec
      # tolerates 5 melts in 60s and blows on the 6th — but the fuse is GLOBAL,
      # and a straggler process from an earlier test erroring through this same
      # fuse adds an ambient melt that shifts the threshold. Counting to six
      # made that a CI-only flake: the sixth lookup found the fuse already
      # blown and made no request. The invariants under test are threshold-free:
      # every pre-blow failure costs exactly one HTTP call, and once blown,
      # lookups stop calling out.
      blown_at =
        Enum.find(1..10, fn _ ->
          assert ISBNResolver.cover_by_isbn("9780156001311") == nil

          receive do
            {MockHttpClient, :request, _} -> false
          after
            0 -> true
          end
        end)

      assert blown_at, "ten erroring lookups never blew the :google_books_fuse"
      # Blowing later than the spec's tolerated-5-plus-blowing-6th (observed at
      # the no-request 7th) means melts are not reaching the fuse; blowing
      # before a single real request got through means the fuse never re-armed.
      assert blown_at in 2..7

      # Once blown it stays blown for this window: the next lookup makes NO
      # request either.
      assert ISBNResolver.cover_by_isbn("9780156001311") == nil
      refute_received {MockHttpClient, :request, _}
    end
  end
end
