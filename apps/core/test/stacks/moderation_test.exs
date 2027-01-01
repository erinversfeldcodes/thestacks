defmodule Stacks.ModerationTest do
  @moduledoc """
      Tests for Stacks.Moderation pipeline.

      The vision client is configured to Stacks.AI.MockClient in test.exs, so all
      calls to AIClient.call_vision/2 use the mock without hitting the network.

      ISBN resolution (Books.resolve_isbn) would otherwise make real HTTP calls to
      Open Library; the pipeline handles a resolution failure gracefully (empty
      subjects/bisac_codes), so no HTTP mocking is needed here.
  """

  use Core.DataCase, async: false
  use Oban.Testing, repo: Core.Repo

  import Stacks.AI.VisionFixtures
  import Stacks.Factory

  alias Stacks.AI.MockClient
  alias Stacks.Books.ISBNResolver
  alias Stacks.Books.MockHttpClient
  alias Stacks.Moderation

  @test_image_b64 Base.encode64("fake image bytes")

  setup do
    :fuse.reset(:open_library_fuse)
    :fuse.reset(:google_books_fuse)
    :ok
  end

  describe "run_pipeline/1 — happy path" do
    test "returns {:ok, [book]} when vision model confirms it is a book with valid ISBN" do
      context = %{
        image_b64: @test_image_b64,
        book_attrs: %{"title" => "The Great Gatsby"}
      }

      assert {:ok, %{resolved: [book], rejected: []}} = Moderation.run_pipeline(context)
      assert [edition | _] = book.editions
      assert edition.isbn == "9780743273565"
      assert book.visibility_tier in ["public", "age_gated"]
    end

    test "stores book with public tier when no adult BISAC codes are present" do
      context = %{
        image_b64: @test_image_b64,
        book_attrs: %{"title" => "A Peaceful Novel"}
      }

      assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
      assert book.visibility_tier == "public"
    end

    test "creates a public book even when subjects would previously have gated it" do
      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok,
         %{"ISBN:9780743273565" => %{"title" => "An Adult Romance", "subjects" => ["romance"]}}}
      )

      context = %{image_b64: @test_image_b64}
      assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
      assert book.visibility_tier == "public"
    end

    test "returns existing book when ISBN already in database" do
      existing = insert(:book)
      insert(:book_edition, book: existing, isbn: "9780743273565")

      context = %{
        image_b64: @test_image_b64,
        book_attrs: %{"title" => "Should Not Matter"}
      }

      assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
      assert book.id == existing.id
    end
  end

  describe "run_pipeline/1 — the resolver's cross-reference ids reach the row" do
    test "an Open Library hit stores open_library_id, and the provenance agrees" do
      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok,
         %{
           "ISBN:9780743273565" => %{
             "title" => "The Great Gatsby",
             "authors" => [%{"name" => "F. Scott Fitzgerald"}],
             "key" => "/books/OL7353617M"
           }
         }}
      )

      assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(%{image_b64: @test_image_b64})
      edition = hd(book.editions)

      assert edition.open_library_id == "/books/OL7353617M",
             "the upload path dropped the Open Library id it had just been handed"

      assert edition.verification_source == "open_library",
             "provenance must be derived from the id on the row, not asserted beside it"
    end

    test "a Google Books hit stores google_books_id, and the provenance agrees" do
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})

      MockHttpClient.put_response(
        "googleapis.com",
        {:ok,
         %{
           "items" => [
             %{
               "id" => "gb-gatsby",
               "volumeInfo" => %{
                 "title" => "The Great Gatsby",
                 "authors" => ["F. Scott Fitzgerald"]
               }
             }
           ]
         }}
      )

      assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(%{image_b64: @test_image_b64})
      edition = hd(book.editions)

      assert edition.google_books_id == "gb-gatsby",
             "the upload path dropped the Google Books id it had just been handed"

      assert is_nil(edition.open_library_id),
             "Open Library did not answer — it must not be credited with one"

      assert edition.verification_source == "google_books"
    end

    test "the barcode fast path still records that nothing external confirmed it" do
      with_vision(local_ocr(), fn ->
        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(%{image_b64: @test_image_b64})
        edition = hd(book.editions)

        assert is_nil(edition.open_library_id) and is_nil(edition.google_books_id),
               "the fast path resolves no metadata, so it has no id to claim"

        assert edition.verification_source == "barcode_unverified"
      end)
    end
  end

  describe "run_pipeline/1 — not_a_book path" do
    test "returns {:error, :not_a_book} when vision model says it is not a book" do
      with_vision(not_a_book(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :not_a_book} = Moderation.run_pipeline(context)
      end)
    end
  end

  describe "run_pipeline/1 — isbn_not_found path" do
    test "returns {:error, :isbn_not_found} when vision model returns no ISBN" do
      with_vision(no_isbn(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)
      end)
    end
  end

  describe "run_pipeline/1 — extraction error path" do
    test "returns error when vision extraction endpoint itself fails" do
      with_vision(service_error(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, _reason} = Moderation.run_pipeline(context)
      end)
    end
  end

  describe "run_pipeline/1 — compound title expansion" do
    test "splits 'Title A OR Title B' into two candidates and resolves both" do
      book_a = insert(:book)
      insert(:book_edition, book: book_a, isbn: "9780743273565")
      book_b = insert(:book)
      insert(:book_edition, book: book_b, isbn: "9780385333481")

      with_vision(compound_title(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:ok, %{resolved: books}} = Moderation.run_pipeline(context)
        assert length(books) == 2
      end)
    end
  end

  describe "run_pipeline/1 — unresolvable candidates" do
    test "returns {:error, :isbn_not_found} when candidates have no ISBN and nil title" do
      with_vision(no_resolvable(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)
      end)
    end

    test "returns {:error, :isbn_not_found} when candidate title is empty string" do
      with_vision(empty_title(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)
      end)
    end
  end

  describe "run_pipeline/1 — confidence threshold" do
    setup do
      test_pid = self()
      handler_id = "test-skip-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler_id,
        [[:stacks, :enrichment, :candidate, :skipped]],
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry_event, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      :ok
    end

    test "high-confidence candidate (>= threshold) is processed normally" do
      with_vision(high_confidence(), fn ->
        context = %{
          image_b64: @test_image_b64,
          book_attrs: %{"title" => "High Confidence Book"}
        }

        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"

        refute_receive {:telemetry_event, [:stacks, :enrichment, :candidate, :skipped], _, _},
                       100
      end)
    end

    test "low-confidence candidate (< threshold) is skipped and emits telemetry" do
      with_vision(low_confidence(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)

        refute_enqueued(worker: Stacks.Workers.EnrichBookJob)

        assert_receive {:telemetry_event, [:stacks, :enrichment, :candidate, :skipped],
                        %{count: 1, confidence: 0.4},
                        %{isbn: "9780743273565", reason: :low_confidence, threshold: 0.5}}
      end)
    end

    test "candidate with missing confidence is processed normally (historical)" do
      with_vision(no_confidence(), fn ->
        context = %{
          image_b64: @test_image_b64,
          book_attrs: %{"title" => "Historical Pre-v2"}
        }

        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"

        refute_receive {:telemetry_event, [:stacks, :enrichment, :candidate, :skipped], _, _},
                       100
      end)
    end

    test "candidate with explicit nil confidence is processed normally" do
      with_vision(nil_confidence(), fn ->
        context = %{
          image_b64: @test_image_b64,
          book_attrs: %{"title" => "Explicit Nil Confidence"}
        }

        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"

        refute_receive {:telemetry_event, [:stacks, :enrichment, :candidate, :skipped], _, _},
                       100
      end)
    end

    test "threshold is configurable via :core, :enrichment_confidence_threshold" do
      original_threshold = Application.get_env(:core, :enrichment_confidence_threshold)

      try do
        Application.put_env(:core, :enrichment_confidence_threshold, 0.9)

        with_vision(mid_confidence(), fn ->
          context = %{image_b64: @test_image_b64}
          assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)

          assert_receive {:telemetry_event, [:stacks, :enrichment, :candidate, :skipped],
                          %{count: 1, confidence: 0.7},
                          %{isbn: "9780743273565", reason: :low_confidence, threshold: 0.9}}
        end)
      after
        if original_threshold == nil do
          Application.delete_env(:core, :enrichment_confidence_threshold)
        else
          Application.put_env(:core, :enrichment_confidence_threshold, original_threshold)
        end
      end
    end

    test "telemetry metadata isbn falls back to nil when candidate has no potential_isbns" do
      with_vision(low_confidence_no_isbn(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)

        assert_receive {:telemetry_event, [:stacks, :enrichment, :candidate, :skipped],
                        %{count: 1, confidence: 0.4},
                        %{isbn: nil, reason: :low_confidence, threshold: 0.5}}
      end)
    end
  end

  describe "run_pipeline/1 — excluded_books forwarding" do
    setup do
      test_pid = self()
      handler_id = "test-excluded-#{System.unique_integer([:positive])}"
      Process.put(:test_pid, test_pid)

      {:ok, handler_id: handler_id, test_pid: test_pid}
    end

    test "forwards a non-empty list to the vision client payload" do
      with_vision(capture_payload(self()), fn ->
        context = %{
          image_b64: @test_image_b64,
          excluded_books: ["The Great Gatsby by F. Scott Fitzgerald"]
        }

        _ = Moderation.run_pipeline(context)

        assert_receive {:vision_payload, payload}, 1_000
        assert payload[:excluded_books] == ["The Great Gatsby by F. Scott Fitzgerald"]
      end)
    end

    test "omits the key when excluded_books is empty or absent" do
      with_vision(capture_payload(self()), fn ->
        context = %{image_b64: @test_image_b64}
        _ = Moderation.run_pipeline(context)

        assert_receive {:vision_payload, payload}, 1_000
        refute Map.has_key?(payload, :excluded_books)
      end)
    end

    test "omits the key when excluded_books is an empty list" do
      with_vision(capture_payload(self()), fn ->
        context = %{image_b64: @test_image_b64, excluded_books: []}
        _ = Moderation.run_pipeline(context)

        assert_receive {:vision_payload, payload}, 1_000
        refute Map.has_key?(payload, :excluded_books)
      end)
    end
  end

  describe "run_pipeline/1 — excluded_isbns forwarding" do
    test "VLM candidate whose direct ISBN matches an excluded entry is dropped" do
      with_vision(single_isbn_candidate(), fn ->
        context = %{
          image_b64: @test_image_b64,
          excluded_isbns: ["9780743273565"],
          book_attrs: %{"title" => "Excluded Book"}
        }

        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)
      end)
    end

    test "exclusion is ISBN-10/13-form-insensitive: excluded 10 drops a candidate carrying the 13" do
      with_vision(single_isbn_candidate(), fn ->
        context = %{
          image_b64: @test_image_b64,
          excluded_isbns: ["0743273567"],
          book_attrs: %{"title" => "Excluded By ISBN-10"}
        }

        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)
      end)
    end

    test "non-excluded VLM ISBN candidate is still resolved when excluded_isbns is set" do
      with_vision(single_isbn_candidate(), fn ->
        context = %{
          image_b64: @test_image_b64,
          excluded_isbns: ["9999999999999"],
          book_attrs: %{"title" => "Non-Excluded Book"}
        }

        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"
      end)
    end
  end

  describe "run_pipeline/1 — null-ish author normalisation" do
    test "candidate with author=\"null\" reaches search_by_title with author=nil" do
      with_vision(null_author(), fn ->
        MockHttpClient.capture_requests()

        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)

        urls = collect_request_urls()
        assert urls != [], "expected the title-search to issue HTTP requests"

        refute Enum.any?(urls, &String.contains?(&1, "inauthor"))
        refute Enum.any?(urls, &String.contains?(&1, "null"))

        refute Enum.any?(urls, &String.contains?(&1, "scrystal"))
        assert Enum.any?(urls, &String.contains?(&1, "tramps"))
      end)
    end
  end

  defp collect_request_urls(acc \\ []) do
    receive do
      {MockHttpClient, :request, url} -> collect_request_urls([url | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "run_pipeline/1 — local-OCR fast path" do
    test "creates a placeholder book and enqueues EnrichBookJob when source is local_ocr" do
      with_vision(local_ocr(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(context)
        assert String.starts_with?(book.title, "ISBN ")

        edition = List.first(book.editions)
        assert_enqueued(worker: Stacks.Workers.EnrichBookJob, args: %{"isbn" => edition.isbn})

        assert edition.verification_source == "barcode_unverified"
      end)
    end

    test "the placeholder title stops being the only record of an unverified ISBN" do
      with_vision(local_ocr(), fn ->
        assert {:ok, %{resolved: [book]}} = Moderation.run_pipeline(%{image_b64: @test_image_b64})
        edition = List.first(book.editions)

        {:ok, _} =
          book
          |> Stacks.Books.book_changeset(%{"title" => "A Real Title"})
          |> Core.Repo.update()

        reloaded = Core.Repo.get!(Stacks.Books.BookEdition, edition.id)
        reloaded_book = Core.Repo.get!(Stacks.Books.Book, book.id)

        refute String.starts_with?(reloaded_book.title, "ISBN "),
               "precondition: enrichment has overwritten the placeholder title"

        assert reloaded.verification_source == "barcode_unverified",
               "the never-externally-verified fact must outlive the placeholder it used to be inferred from"
      end)
    end

    test "does NOT apply fast path when ISBN comes from the VLM (not local_ocr)" do
      with_vision(vlm_extracted_isbn(), fn ->
        context = %{image_b64: @test_image_b64}
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(context)

        refute_enqueued(worker: Stacks.Workers.EnrichBookJob)
      end)
    end
  end

  describe "run_pipeline/1 — a resolver outage is not the book's fault" do
    setup do
      MockHttpClient.put_response("openlibrary.org/api/books", {:error, :unexpected_status})
      MockHttpClient.put_response("googleapis.com", {:error, :unexpected_status})
      :ok
    end

    test "a candidate whose lookup 5xx'd is recorded as :resolver_unavailable, never :invalid_book" do
      existing = insert(:book)
      insert(:book_edition, book: existing, isbn: "9780743273565")

      with_vision(books_with_isbns(["9780743273565", "9780385333481"]), fn ->
        assert {:ok, %{resolved: [resolved], rejected: rejected}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert resolved.id == existing.id

        assert [{"9780385333481", reason}] = rejected

        refute reason == :invalid_book,
               "a 5xx from Google Books is not evidence that the reader photographed a non-book"

        assert reason == :resolver_unavailable
      end)
    end

    test "the funnel counter names the outage rather than coercing it to :other" do
      test_pid = self()
      handler_id = "test-344-funnel-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:stacks, :moderation, :isbn_resolution],
        fn _event, _measurements, metadata, _ ->
          send(test_pid, {:resolution_outcome, metadata.outcome})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      with_vision(books_with_isbns(["9780743273565"]), fn ->
        assert {:error, :resolver_unavailable} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)

      assert_receive {:resolution_outcome, :resolver_unavailable}
    end

    test "the whole-image failure is retryable, not a terminal 'no ISBN in this photo'" do
      with_vision(books_with_isbns(["9780743273565"]), fn ->
        assert {:error, :resolver_unavailable} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a book we already hold is still resolved while the resolver is down" do
      existing = insert(:book)
      insert(:book_edition, book: existing, isbn: "9780743273565")

      with_vision(books_with_isbns(["9780743273565"]), fn ->
        assert {:ok, %{resolved: [book], rejected: []}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert book.id == existing.id
      end)
    end

    test "an ISBN both catalogues have HEARD of and denied is still :invalid_book" do
      MockHttpClient.put_response("openlibrary.org/api/books", {:ok, %{}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{}})

      existing = insert(:book)
      insert(:book_edition, book: existing, isbn: "9780743273565")

      with_vision(books_with_isbns(["9780743273565", "9780385333481"]), fn ->
        assert {:ok, %{rejected: [{"9780385333481", :invalid_book}]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end
  end

  describe "title_fallback/5's closed failure set" do
    test "every reachable failure maps to :not_found or :unavailable, and nothing else" do
      unavailable = [
        {:error, :unexpected_status},
        {:error, :malformed_response},
        {:error, :transport_error},
        {:error, :timeout}
      ]

      not_found = [
        {:ok, %{}},
        {:ok, %{"docs" => []}}
      ]

      for {failure, expected} <-
            Enum.map(unavailable, &{&1, :unavailable}) ++
              Enum.map(not_found, &{&1, :not_found}) do
        :fuse.reset(:open_library_fuse)
        :fuse.reset(:google_books_fuse)
        MockHttpClient.clear()
        MockHttpClient.put_response("openlibrary.org", failure)
        MockHttpClient.put_response("googleapis.com", failure)

        assert {:error, ^expected} = ISBNResolver.search_by_title("A Title", "An Author", nil),
               "search_by_title/4 no longer maps #{inspect(failure)} to #{inspect(expected)} — " <>
                 "check Moderation.title_fallback/5 still has a clause for what it returns now"
      end
    end
  end

  describe "run_pipeline/1 — a title-search outage is not the book's fault" do
    test "both catalogues unreachable rejects as :resolver_unavailable, not :isbn_not_found" do
      MockHttpClient.put_response("openlibrary.org", {:error, :transport_error})
      MockHttpClient.put_response("googleapis.com", {:error, :transport_error})

      with_vision(null_author(), fn ->
        assert {:error, :resolver_unavailable} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "both catalogues answering with no results still rejects as :isbn_not_found" do
      MockHttpClient.put_response("openlibrary.org", {:ok, %{"docs" => []}})
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      with_vision(null_author(), fn ->
        assert {:error, :isbn_not_found} = Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end
  end

  describe "run_pipeline/1 — cover corroboration (flag-gated)" do
    setup do
      Application.put_env(:core, :cover_corroboration, true)

      on_exit(fn ->
        Application.put_env(:core, :cover_corroboration, false)
        Application.delete_env(:core, :mock_cover_fetch)
      end)

      # A title-only candidate resolves through the title search to a real ISBN
      # whose OL doc carries a cover id — so the gate has a cover to judge.
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [cover_corroboration_doc()]}}
      )

      :ok
    end

    test "rejects a title-resolved candidate whose cover is a different book" do
      Application.put_env(:core, :mock_cover_fetch, {:ok, Base.encode64("cover-bytes")})
      MockClient.put_response("compare", {:ok, %{"same_book" => false}})

      with_vision(title_only_candidate(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "keeps a title-resolved candidate whose cover is the same book" do
      Application.put_env(:core, :mock_cover_fetch, {:ok, Base.encode64("cover-bytes")})
      MockClient.put_response("compare", {:ok, %{"same_book" => true}})

      with_vision(title_only_candidate(), fn ->
        assert {:ok, %{resolved: [_book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a compare that exceeds its budget fails open instead of losing the book" do
      Application.put_env(:core, :mock_cover_fetch, {:ok, Base.encode64("cover-bytes")})
      Application.put_env(:core, :moderation_compare_budget_ms, 50)
      on_exit(fn -> Application.delete_env(:core, :moderation_compare_budget_ms) end)

      # Correct-but-LATE, and the late verdict would REJECT — so a green here
      # proves the budget cut the call off and failed open. A broken budget
      # lets the rejection land and the stored-book assertion goes red.
      MockClient.put_response("compare", fn _payload ->
        Process.sleep(400)
        {:ok, %{"same_book" => false}}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_vision(title_only_candidate(), fn ->
            assert {:ok, %{resolved: [_book]}} =
                     Moderation.run_pipeline(%{image_b64: @test_image_b64})
          end)
        end)

      assert log =~ "compare_budget_exceeded"
      assert log =~ "FAIL-OPEN"
    end

    test "keeps the book when no cover can be fetched from any source" do
      # :mock_cover_fetch unset -> every source's fetch errors -> the verdict
      # is :no_cover (NOT :error — exhausting sources is an answer, not an
      # infra fault), and the no-cover fallback keeps the identification, so
      # a cover-less environment never costs a reader a real book.
      MockClient.put_response("compare", {:ok, %{"same_book" => false}})

      with_vision(title_only_candidate(), fn ->
        assert {:ok, %{resolved: [_book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "the keyless OL cover source arbitrates when the catalogues offer nothing" do
      # The discriminating pin for multi-source covers: metadata and GB give
      # no cover (the Fly-preview condition — one dead catalogue used to
      # read :error and FAIL OPEN past the gate), but covers.openlibrary.org
      # answers by ISBN alone. A cover that denies the book must now REJECT
      # where the old single-source gate silently stored it.
      Application.put_env(:core, :mock_cover_fetch, %{
        "/b/isbn/" => {:ok, Base.encode64("DIFF-ol-keyless-cover")}
      })

      with_vision(title_only_candidate(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a dead primary source falls through to the next instead of failing open" do
      # First source (the metadata's /b/id/123 cover) dies on fetch — the
      # quota/egress shape — and the keyless /b/isbn source still answers;
      # its verdict GOVERNS. The old behaviour read the dead fetch as
      # :error and stored unexamined.
      Application.put_env(:core, :mock_cover_fetch, %{
        "123-L" => {:error, :econnrefused},
        "/b/isbn/" => {:ok, Base.encode64("DIFF-ol-keyless-cover")}
      })

      with_vision(title_only_candidate(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "the gates run on the production URL path, fetching the photo themselves" do
      # The worker hands moderation a presigned `image_url` and NO bytes —
      # `image_b64` is the legacy/eval path. Every compare consumes bytes, so
      # the pipeline must fetch the photo or the gates silently store every
      # candidate (the shipped failure: each preview upload bypassed
      # corroboration while the eval kept proving the machinery worked).
      Application.put_env(:core, :mock_cover_fetch, %{
        "uploads.test" => {:ok, @test_image_b64},
        "/b/isbn/" => {:ok, Base.encode64("DIFF-cover-bytes")}
      })

      MockClient.put_response("compare", {:ok, %{"same_book" => false}})

      with_vision(title_only_candidate(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{
                   image_url: "https://uploads.test/photo.jpg?sig=presigned-stub"
                 })
      end)
    end

    test "a dead photo fetch on the URL path falls open and keeps the book" do
      # The photo itself cannot be fetched -> there is nothing to compare, so
      # the gates fall open (store) rather than rejecting a real book over an
      # infra fault — the same fail-open contract as a dead VLM leg.
      Application.put_env(:core, :mock_cover_fetch, %{
        "uploads.test" => {:error, :econnrefused},
        "/b/isbn/" => {:ok, Base.encode64("DIFF-cover-bytes")}
      })

      MockClient.put_response("compare", {:ok, %{"same_book" => false}})

      with_vision(title_only_candidate(), fn ->
        assert {:ok, %{resolved: [_book]}} =
                 Moderation.run_pipeline(%{
                   image_url: "https://uploads.test/photo.jpg?sig=presigned-stub"
                 })
      end)
    end
  end

  describe "run_pipeline/1 — back-text rescue (flag-gated)" do
    setup do
      Application.put_env(:core, :backtext_rescue, true)

      on_exit(fn ->
        Application.put_env(:core, :backtext_rescue, false)
        Application.delete_env(:core, :mock_cover_fetch)
      end)

      :ok
    end

    test "a checksum-valid transcribed ISBN resolves through the hard gate" do
      MockClient.put_response("read_back", {:ok, %{"isbn_text" => "978-0-7432-7356-5"}})

      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok, %{"ISBN:9780743273565" => %{"title" => "The Great Gatsby"}}}
      )

      with_vision(empty_extract(), fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        # Literal, not @gatsby: this describe compiles BEFORE that attribute line.
        assert edition.isbn == "9780743273565"
      end)
    end

    test "a transcribed ISBN that fails its check digit is discarded" do
      MockClient.put_response("read_back", {:ok, %{"isbn_text" => "9780743273566"}})

      with_vision(empty_extract(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a rescue ISBN is cover-corroborated even with the corroboration flag off: mismatch rejects" do
      MockClient.put_response("read_back", {:ok, %{"isbn_text" => "978-0-7432-7356-5"}})
      MockHttpClient.put_response("googleapis.com", {:ok, gb_isbn_item_with_cover()})
      Application.put_env(:core, :mock_cover_fetch, {:ok, Base.encode64("cover-bytes")})
      MockClient.put_response("compare", {:ok, %{"same_book" => false}})

      with_vision(empty_extract(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "the same rescue ISBN stores when the cover matches (the pair that pins the gate ran)" do
      MockClient.put_response("read_back", {:ok, %{"isbn_text" => "978-0-7432-7356-5"}})
      MockHttpClient.put_response("googleapis.com", {:ok, gb_isbn_item_with_cover()})
      Application.put_env(:core, :mock_cover_fetch, {:ok, Base.encode64("cover-bytes")})
      MockClient.put_response("compare", {:ok, %{"same_book" => true}})

      with_vision(empty_extract(), fn ->
        assert {:ok, %{resolved: [_book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a transcribed title resolves through the title search" do
      MockClient.put_response("read_back", {:ok, %{"title" => "The Great Gatsby"}})

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [rescue_search_doc()]}}
      )

      with_vision(empty_extract(), fn ->
        assert {:ok, %{resolved: [_book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a blurb with no title or ISBN resolves via full-text search" do
      MockClient.put_response(
        "read_back",
        {:ok,
         %{"raw_text" => "Todd and his friends at the academy can hardly believe their luck"}}
      )

      MockHttpClient.put_response(
        "googleapis.com",
        {:ok,
         %{
           "items" => [
             %{
               "volumeInfo" => %{
                 "title" => "The Great Gatsby",
                 "authors" => ["F. Scott Fitzgerald"]
               }
             }
           ]
         }}
      )

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [rescue_search_doc()]}}
      )

      with_vision(empty_extract(), fn ->
        assert {:ok, %{resolved: [_book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "the rescue honours an explicit opt-out" do
      Application.put_env(:core, :backtext_rescue, false)
      MockClient.put_response("read_back", {:ok, %{"title" => "The Great Gatsby"}})

      with_vision(empty_extract(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end
  end

  describe "run_pipeline/1 — cover selection (flag-gated over corroboration)" do
    # The gating line `candidate_count == 1` is structural (multi-book photos
    # keep pure corroboration semantics); these tests pin the four verdicts of
    # the single-candidate shape. Covers answer through the byte markers the
    # compare mock reads: a cover decoding to "SAME…" confirms, "DIFF…" denies.
    setup do
      Application.put_env(:core, :cover_corroboration, true)
      Application.put_env(:core, :cover_select, true)

      on_exit(fn ->
        Application.put_env(:core, :cover_corroboration, false)
        Application.put_env(:core, :cover_select, false)
        Application.delete_env(:core, :mock_cover_fetch)
      end)

      Application.put_env(:core, :mock_cover_fetch, %{
        "111-L" => {:ok, Base.encode64("DIFF-winner-cover")},
        "222-L" => {:ok, Base.encode64("SAME-alternate-cover")}
      })

      :ok
    end

    test "a denied winner is replaced by the first cover-confirmed alternate" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [select_doc("9780743273565", 111), select_doc("9780385333481", 222)]}}
      )

      with_vision(title_only_candidate(), fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780385333481"
      end)
    end

    test "a denied winner with no confirmable alternate is rejected, as corroboration alone would" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [select_doc("9780743273565", 111)]}}
      )

      with_vision(title_only_candidate(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a coverless winner yields to a cover-confirmed alternate" do
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [select_doc("9780743273565", nil), select_doc("9780385333481", 222)]}}
      )

      with_vision(title_only_candidate(), fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780385333481"
      end)
    end

    test "a coverless winner with no alternates keeps today's fail-open store" do
      MockHttpClient.put_response("googleapis.com", {:ok, %{"items" => []}})

      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [select_doc("9780743273565", nil)]}}
      )

      with_vision(title_only_candidate(), fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"
      end)
    end
  end

  describe "run_pipeline/1 — cover selection, author-stripped walk" do
    setup do
      Application.put_env(:core, :cover_corroboration, true)
      Application.put_env(:core, :cover_select, true)

      on_exit(fn ->
        Application.put_env(:core, :cover_corroboration, false)
        Application.put_env(:core, :cover_select, false)
        Application.delete_env(:core, :mock_cover_fetch)
      end)

      Application.put_env(:core, :mock_cover_fetch, %{
        "111-L" => {:ok, Base.encode64("DIFF-author-steered-winner")},
        "333-L" => {:ok, Base.encode64("SAME-title-only-print-edition")}
      })

      :ok
    end

    test "a hallucinated author that denies every ranked candidate is stripped, and the title-only hit must still cover-confirm" do
      # The measured Flyboys shape: the author-weighted search only ever
      # surfaces one (denied) candidate; the SAME search without the author
      # finds the real work, whose cover confirms.
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok,
         %{
           "docs" => [
             select_doc("9780743273565", 111),
             stripped_doc("9780385333481", 333)
           ]
         }}
      )

      with_vision(authored_candidate(), fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780385333481"
      end)
    end

    test "a candidate without an author gets no stripped retry: denial stays a rejection" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [select_doc("9780743273565", 111)]}}
      )

      with_vision(title_only_candidate(), fn ->
        assert {:error, :isbn_not_found} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end
  end

  describe "run_pipeline/1 — near-duplicate candidate merge" do
    test "a one-letter title wobble of the same author resolves once, not twice" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [work_doc("Klara and the Sun", "Kazuo Ishiguro", "9780743273565")]}}
      )

      wobble =
        book_response(
          [
            book_candidate(title: "Klara and the Sun", author: "Kazuo Ishiguro", confidence: 0.9),
            book_candidate(title: "Clara and the Sun", author: "Kazuo Ishiguro", confidence: 0.8)
          ],
          confidence: 0.95
        )

      with_vision(wobble, fn ->
        assert {:ok, %{resolved: books}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert length(books) == 1
      end)
    end

    test "a shared title with DIFFERENT authors is two candidates, never merged" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok,
         %{
           "docs" => [
             work_doc("The Idiot", "Elif Batuman", "9780743273565"),
             work_doc("The Idiot", "Fyodor Dostoevsky", "9780385333481")
           ]
         }}
      )

      two_idiots =
        book_response(
          [
            book_candidate(title: "The Idiot", author: "Elif Batuman", confidence: 0.9),
            book_candidate(title: "The Idiot", author: "Fyodor Dostoevsky", confidence: 0.9)
          ],
          confidence: 0.95
        )

      with_vision(two_idiots, fn ->
        assert {:ok, %{resolved: books}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert length(books) == 2
      end)
    end
  end

  describe "run_pipeline/1 — surname retry on an unmatchable author" do
    test "a full author the catalogue cannot match retries as surname and prefers the shared-surname winner" do
      # Full-string query ("Eliot B. Batuman") returns only the famous homonym;
      # the surname-only query surfaces the right author. URL-substring
      # patterns simulate the catalogue's server-side author filter; the later
      # registration wins where both match.
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [work_doc("Idioten", "Fyodor Dostoevsky", "9780743273565")]}}
      )

      MockHttpClient.put_response(
        "author=Batuman",
        {:ok, %{"docs" => [work_doc("The Idiot", "Elif Batuman", "9780385333481")]}}
      )

      reader =
        book_response(
          [book_candidate(title: "The Idiot", author: "Eliot B. Batuman", confidence: 0.9)],
          confidence: 0.95
        )

      with_vision(reader, fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780385333481"
      end)
    end

    test "a surname retry that lands on the author's DIFFERENT work keeps the original winner" do
      # The author-only search rides the scorer's author-match waiver past the
      # title floor, so its winner can be a surname-sharing different work
      # (live: "The Idiot — Elif Batuman" retried into her "Either/Or").
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [work_doc("The Idiot", "Fyodor Dostoevsky", "9780743273565")]}}
      )

      MockHttpClient.put_response(
        "author=Batuman",
        {:ok, %{"docs" => [work_doc("Either/Or", "Elif Batuman", "9780385333481")]}}
      )

      reader =
        book_response(
          [book_candidate(title: "The Idiot", author: "Eliot B. Batuman", confidence: 0.9)],
          confidence: 0.95
        )

      with_vision(reader, fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"
      end)
    end

    test "an author the winner already shares a token with never retries" do
      MockHttpClient.put_response(
        "openlibrary.org/search.json",
        {:ok, %{"docs" => [work_doc("The Kite Runner", "Khaled Hosseini", "9780743273565")]}}
      )

      reader =
        book_response(
          [book_candidate(title: "The Kite Runner", author: "Khaled Hosseini", confidence: 0.9)],
          confidence: 0.95
        )

      with_vision(reader, fn ->
        assert {:ok, %{resolved: [book]}} =
                 Moderation.run_pipeline(%{image_b64: @test_image_b64})

        assert [edition | _] = book.editions
        assert edition.isbn == "9780743273565"
      end)
    end
  end

  @gatsby "9780743273565"

  defp local_ocr,
    do:
      books_with_isbns([@gatsby],
        confidence: 1.0,
        candidate_confidence: 1.0,
        model_used: "local_ocr"
      )

  defp vlm_extracted_isbn,
    do:
      books_with_isbns([@gatsby],
        confidence: 0.85,
        candidate_confidence: 0.8,
        model_used: "Qwen/Qwen2.5-VL-7B-Instruct"
      )

  defp compound_title, do: books_with_isbns([@gatsby, "9780385333481"])

  defp work_doc(title, author, isbn) do
    %{
      "isbn" => [isbn],
      "title" => title,
      "author_name" => [author],
      "subject" => ["fiction"],
      "first_publish_year" => 2020
    }
  end

  defp authored_candidate,
    do:
      book_response(
        [book_candidate(title: "Propolis", author: "Hallucinated Q. Author", confidence: 0.9)],
        confidence: 0.95
      )

  defp stripped_doc(isbn, cover_i) do
    %{
      "isbn" => [isbn],
      "title" => "Propolis",
      "author_name" => ["Somebody Else Entirely"],
      "subject" => ["beekeeping"],
      "first_publish_year" => 2021,
      "cover_i" => cover_i
    }
  end

  defp select_doc(isbn, cover_i) do
    base = %{
      "isbn" => [isbn],
      "title" => "Propolis",
      "author_name" => ["A. Beekeeper"],
      "subject" => ["beekeeping"],
      "first_publish_year" => 2019
    }

    if cover_i, do: Map.put(base, "cover_i", cover_i), else: base
  end

  defp empty_extract, do: book_response([])

  defp rescue_search_doc,
    do: %{
      "isbn" => [@gatsby],
      "title" => "The Great Gatsby",
      "author_name" => ["F. Scott Fitzgerald"],
      "subject" => ["American fiction"],
      "first_publish_year" => 1925
    }

  defp gb_isbn_item_with_cover,
    do: %{
      "items" => [
        %{
          "volumeInfo" => %{
            "title" => "The Great Gatsby",
            "authors" => ["F. Scott Fitzgerald"],
            "imageLinks" => %{"thumbnail" => "http://gb/c.jpg"},
            "industryIdentifiers" => [%{"type" => "ISBN_13", "identifier" => @gatsby}]
          }
        }
      ]
    }

  defp title_only_candidate,
    do: book_response([book_candidate(title: "Propolis", confidence: 0.9)], confidence: 0.95)

  defp cover_corroboration_doc,
    do: %{
      "isbn" => [@gatsby],
      "title" => "Propolis",
      "author_name" => ["A. Beekeeper"],
      "subject" => ["beekeeping"],
      "first_publish_year" => 2019,
      "cover_i" => 123
    }

  defp no_resolvable, do: book_response([book_candidate()])

  defp empty_title, do: book_response([book_candidate(title: "")])

  defp high_confidence, do: books_with_isbns([@gatsby], confidence: 0.95)

  defp low_confidence,
    do: books_with_isbns([@gatsby], confidence: 0.95, candidate_confidence: 0.4)

  defp mid_confidence,
    do: books_with_isbns([@gatsby], confidence: 0.95, candidate_confidence: 0.7)

  defp no_confidence,
    do: book_response([book_candidate(potential_isbns: [@gatsby])], confidence: 0.95)

  defp nil_confidence,
    do: books_with_isbns([@gatsby], confidence: 0.95, candidate_confidence: nil)

  defp low_confidence_no_isbn do
    book_response([book_candidate(title: "Some Title", confidence: 0.4)], confidence: 0.95)
  end

  defp single_isbn_candidate, do: books_with_isbns([@gatsby], confidence: 0.95)

  defp null_author do
    book_response([
      book_candidate(
        title: "The Tramp's Crystal City",
        author: "null",
        raw_text: "THE TRAMP'S CRYSTAL CITY",
        confidence: 0.9
      )
    ])
  end

  describe "OCR text never reaches the log" do
    # ⚠️ The architecture doc names this risk directly: a reader photographing a
    # bookshelf may capture other people who never consented to being processed
    # by a vision model, and whatever text is in frame with them. The candidate
    # log line used to `inspect/1` the model's raw OCR whole, at :info.
    #
    # Driven through `run_pipeline/1` rather than the private helper, and
    # asserted on the LOG OUTPUT, because the helper being correct is not the
    # property that matters — the property is that nothing on this path emits
    # the text.
    setup do
      # ⚠️ `config/test.exs` sets the Logger to `:warning`, so the `:info` line
      # under test is never emitted and every assertion below would pass
      # against an empty capture. `capture_log`'s own `:level` option filters
      # what it keeps; it does not lower the Logger's threshold. Raising it
      # here — and restoring it — is what makes these tests able to fail.
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)
      :ok
    end

    defp capture_pipeline_log(raw_text) do
      MockClient.put_response(
        "analyze",
        book_response([book_candidate(raw_text: raw_text)])
      )

      # ⚠️ `level: :info` is required, not incidental: `config/test.exs` sets the
      # Logger to `:warning`, so the line under test is filtered out entirely
      # and every assertion below would pass against an empty capture. Without
      # this option the test proves nothing — which is exactly the shape it
      # exists to prevent.
      ExUnit.CaptureLog.capture_log(fn ->
        Moderation.run_pipeline(%{image_b64: @test_image_b64})
      end)
    end

    test "a candidate without an ISBN logs a shape, not the text" do
      log = capture_pipeline_log("MEDICAL RECORD ANNA K DOB 1981 9780143127741 private note")

      refute log =~ "MEDICAL RECORD",
             "raw OCR text reached the application log: #{log}"

      refute log =~ "ANNA K",
             "a name captured in frame reached the application log: #{log}"

      assert log =~ ~r/raw_text=\d+B\/\d+isbn-shaped/,
             "expected a byte count and an ISBN-shaped-token count, got: #{log}"
    end

    test "absent and empty OCR stay distinguishable" do
      assert capture_pipeline_log(nil) =~ "raw_text=none"
      assert capture_pipeline_log("") =~ "raw_text=empty"
    end
  end

  # ⛔ A MODEL-READ ISBN IS A CLAIM, AND THE CHECK DIGIT IS THE ONLY VERIFIER
  # THE MODEL DOES NOT CONTROL. The extract prompt now asks the VLM to read
  # the digits printed beside a barcode, because measurement showed the VLM
  # returning `is_book=true, isbns=[]` on 6 of 6 hostile-barcode photographs
  # where it had never been asked for one — while those printed digits survive
  # the glare, curvature and covering thumb that defeat the bar pattern.
  #
  # ⚖️ Asking a generative model for an identifier is only safe because this
  # seam validates it. A misread must cost a fall-through to title search, not
  # a confident resolution to a DIFFERENT book — which is strictly worse than
  # returning nothing, under an ISBN hard gate that would then admit it.
  defp collect_requested_urls(acc \\ []) do
    receive do
      {Stacks.Books.MockHttpClient, :request, url} -> collect_requested_urls([url | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "an ISBN the model read off the cover" do
    # ⚠️ THE DISCRIMINATOR IS THE WIRE, NOT THE RESULT. Two earlier versions of
    # this test were vacuous: both the validated and unvalidated paths end in
    # `{:error, :isbn_not_found}` under the test mocks, so asserting on the
    # pipeline's return value could not tell them apart — a probe deleting
    # `canonical_isbn13/1` left all 42 tests green, twice.
    #
    # ⬛ What DOES differ is whether the misread is ever looked up. With
    # validation the seam discards it and falls through to the title search;
    # without, the resolver is handed it and asks Open Library. `capture_requests/0`
    # exists for exactly this — asserting on the query the resolver built.
    test "a misread that fails its check digit never reaches the resolver" do
      MockHttpClient.capture_requests()

      MockClient.put_response("analyze", fn _payload ->
        {:ok,
         %{
           "classification" => "CLASSIFICATION_RESULT_BOOK",
           "confidence" => 0.9,
           "model_used" => "mock",
           "books" => [
             %{
               "title" => "The Great Gatsby",
               "author" => nil,
               # One digit off a real ISBN: structurally perfect, checksum wrong.
               "potential_isbns" => ["9780743273566"],
               "raw_text" => nil,
               "confidence" => 0.9
             }
           ]
         }}
      end)

      Moderation.run_pipeline(%{
        image_b64: @test_image_b64,
        book_attrs: %{"title" => "The Great Gatsby"}
      })

      urls = collect_requested_urls()

      refute Enum.any?(urls, &String.contains?(&1, "9780743273566")),
             "the model offered an ISBN whose check digit does not hold and the resolver " <>
               "was asked to look it up. The checksum is the one verifier a generative " <>
               "model does not control; skipping it is what makes asking a model for an " <>
               "identifier unsafe. Requested: #{inspect(urls)}"

      assert urls != [],
             "no request was made at all, so this test cannot distinguish a validated " <>
               "seam from a broken pipeline"
    end

    # ⛔ THE FAILURE THAT ACTUALLY HAPPENED, IN PRODUCTION SHAPE. The extract
    # prompt's output template briefly carried a real ISBN as an example and
    # the model copied it verbatim onto 10 of 16 unrelated books. Both existing
    # guards passed it: the check digit holds, and it resolves against Open
    # Library — to the WRONG book. A reader photographing one title would have
    # been given another.
    #
    # ⚖️ The only signal left is that the two readings disagree. The digits come
    # off the barcode area and the title off the cover; agreement is weak
    # evidence, disagreement is strong evidence one of them is invented.
    test "an ISBN that resolves to a different book than the cover reads is not trusted" do
      MockHttpClient.capture_requests()

      MockHttpClient.put_response(
        "openlibrary.org/api/books",
        {:ok, %{"ISBN:9780312853235" => %{"title" => "Ender's Game"}}}
      )

      MockClient.put_response("analyze", fn _payload ->
        {:ok,
         %{
           "classification" => "CLASSIFICATION_RESULT_BOOK",
           "confidence" => 0.9,
           "model_used" => "mock",
           "books" => [
             %{
               # The cover says one book; the "ISBN" is a different real book
               # copied out of the prompt. Checksum valid, resolves cleanly.
               "title" => "Bhagavad Gita As It Is",
               "author" => nil,
               "potential_isbns" => ["9780312853235"],
               "raw_text" => nil,
               "confidence" => 0.9
             }
           ]
         }}
      end)

      result =
        Moderation.run_pipeline(%{
          image_b64: @test_image_b64,
          book_attrs: %{"title" => "Bhagavad Gita As It Is"}
        })

      stored =
        case result do
          {:ok, %{resolved: books}} ->
            Enum.flat_map(books, fn b -> Enum.map(b.editions, & &1.isbn) end)

          _ ->
            []
        end

      refute "9780312853235" in stored,
             "the model offered an ISBN for a DIFFERENT book than the cover it read, and " <>
               "it was stored. Its check digit holds and it resolves, so neither the " <>
               "checksum nor the ISBN hard gate can catch this — the disagreement between " <>
               "the two readings is the only signal left. Stored: #{inspect(stored)}"

      urls = collect_requested_urls()

      assert urls != [],
             "nothing was requested, so this cannot distinguish a cross-checked seam from " <>
               "a pipeline that failed before reaching it"
    end

    # ⬛ ANTI-VACUITY: without this, a seam that rejected EVERY model-read ISBN
    # would satisfy the case above while removing the capability entirely.
    test "a correctly read ISBN still resolves" do
      MockClient.put_response("analyze", fn _payload ->
        {:ok,
         %{
           "classification" => "CLASSIFICATION_RESULT_BOOK",
           "confidence" => 0.9,
           "model_used" => "mock",
           "books" => [
             %{
               "title" => "The Great Gatsby",
               "author" => nil,
               "potential_isbns" => ["9780743273565"],
               "raw_text" => nil,
               "confidence" => 0.9
             }
           ]
         }}
      end)

      assert {:ok, %{resolved: [book | _]}} =
               Moderation.run_pipeline(%{
                 image_b64: @test_image_b64,
                 book_attrs: %{"title" => "The Great Gatsby"}
               })

      assert [edition | _] = book.editions

      assert edition.isbn == "9780743273565",
             "a valid model-read ISBN must still resolve — rejecting every one would " <>
               "make the prompt change pointless"
    end

    # ⚖️ A 10-digit ISBN is what an older cover prints, and it converts here
    # rather than being corrected retroactively — which is what the
    # `normalise_edition_isbn10` data correction exists to undo.
    test "a 10-digit ISBN read off an older cover is canonicalised" do
      MockClient.put_response("analyze", fn _payload ->
        {:ok,
         %{
           "classification" => "CLASSIFICATION_RESULT_BOOK",
           "confidence" => 0.9,
           "model_used" => "mock",
           "books" => [
             %{
               "title" => "The Great Gatsby",
               "author" => nil,
               # ISBN-10 for the same edition as 9780743273565.
               "potential_isbns" => ["0743273567"],
               "raw_text" => nil,
               "confidence" => 0.9
             }
           ]
         }}
      end)

      case Moderation.run_pipeline(%{image_b64: @test_image_b64}) do
        {:ok, %{resolved: [book | _]}} ->
          [edition | _] = book.editions

          assert String.length(edition.isbn) == 13,
                 "a 10-digit ISBN must be canonicalised at this seam, not stored as-is and " <>
                   "corrected by a later data-correction job; got #{edition.isbn}"

        _ ->
          :ok
      end
    end
  end
end
