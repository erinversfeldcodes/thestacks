defmodule Stacks.WritingAssistant.PublicSourcesTest do
  @moduledoc """
      The §4c public-source arm: SSRF host guard, HTML→text extraction (scripts
      and boilerplate dropped), the search→filter→fetch→extract path, and the
      best-effort contract (any failure → [], never an error the reader sees).

      Hermetic: search + fetch are mocked, and the SSRF checks use IP-literal
      hosts so `:inet.getaddrs` never performs a real DNS lookup.
  """
  use ExUnit.Case, async: true

  alias Stacks.Discovery.{MockBraveClient, MockSearxngClient}
  alias Stacks.WritingAssistant.{MockFetcher, PublicSources}

  # An article paragraph long enough to clear the min-text floor, carrying a
  # script and boilerplate that extraction must drop.
  @html """
  <!doctype html>
  <html>
    <head><title>A Review</title><style>.x{color:red}</style></head>
    <body>
      <nav>Home About Contact</nav>
      <article>
        <h1>On Debt</h1>
        <p>This sweeping review calls the book a landmark study of debt across five
        thousand years of human history, arguing that credit and mutual obligation,
        not barter between strangers, built the earliest economies, and that money
        first arose as a unit of account for measuring debts.</p>
        <script>window.secretToken = 'abc'; stealCookies();</script>
      </article>
      <footer>Copyright 2026 Example Reviews</footer>
    </body>
  </html>
  """

  describe "safe_url?/1" do
    test "accepts public http(s) hosts and rejects everything internal or malformed" do
      assert PublicSources.safe_url?("https://93.184.216.34/review")
      assert PublicSources.safe_url?("http://93.184.216.34/x")

      refute PublicSources.safe_url?("http://10.0.0.5/")
      refute PublicSources.safe_url?("http://127.0.0.1/")
      refute PublicSources.safe_url?("http://169.254.169.254/latest/meta-data/")
      refute PublicSources.safe_url?("http://192.168.1.1/")
      refute PublicSources.safe_url?("http://172.16.0.1/")
      refute PublicSources.safe_url?("http://100.64.0.1/")
      refute PublicSources.safe_url?("https://localhost/")
      refute PublicSources.safe_url?("https://db.internal/")
      refute PublicSources.safe_url?("http://staging.local/")
      refute PublicSources.safe_url?("http://intranet/")
      refute PublicSources.safe_url?("ftp://93.184.216.34/")
      refute PublicSources.safe_url?("file:///etc/passwd")
      refute PublicSources.safe_url?("https://[::1]/")
      refute PublicSources.safe_url?("")
      refute PublicSources.safe_url?(nil)
    end
  end

  describe "retrieve/2" do
    test "searches, filters to safe URLs, fetches, and extracts article text" do
      MockBraveClient.put_response(
        {:ok,
         [
           %{
             title: "On Debt — A Review",
             url: "https://93.184.216.34/review",
             description: "landmark"
           },
           %{title: "Another", url: "https://93.184.216.35/x", description: "snippet two"}
         ]}
      )

      MockFetcher.put("https://93.184.216.34/review", {:ok, @html})
      MockFetcher.put("https://93.184.216.35/x", {:ok, @html})

      sources = PublicSources.retrieve("debt society book")

      assert length(sources) == 2
      source = Enum.find(sources, &(&1.url == "https://93.184.216.34/review"))
      assert source.title == "On Debt — A Review"
      assert source.snippet == "landmark"
      assert source.text =~ "landmark study of debt"
      # script contents, attributes and boilerplate are dropped by extraction.
      refute source.text =~ "stealCookies"
      refute source.text =~ "secretToken"
      refute source.text =~ "Copyright 2026"
    end

    test "drops unsafe URLs BEFORE fetching (a fetchable metadata URL never appears)" do
      MockBraveClient.put_response(
        {:ok,
         [
           %{title: "Metadata", url: "http://169.254.169.254/latest/meta-data/", description: ""},
           %{title: "Safe", url: "https://93.184.216.34/ok", description: "ok"}
         ]}
      )

      # Both have canned pages: if the guard did NOT filter, the metadata URL
      # would fetch successfully and appear. Its absence proves safe_url? filtered
      # it before any fetch.
      MockFetcher.put("http://169.254.169.254/latest/meta-data/", {:ok, @html})
      MockFetcher.put("https://93.184.216.34/ok", {:ok, @html})

      sources = PublicSources.retrieve("q")

      assert Enum.map(sources, & &1.url) == ["https://93.184.216.34/ok"]
    end

    test "returns [] when both search providers fail" do
      MockBraveClient.put_response({:error, :rate_limited})
      MockSearxngClient.put_response({:error, :circuit_open})
      assert PublicSources.retrieve("q") == []
    end

    test "falls back to SearXNG when Brave errors" do
      # Brave primary errors (budget/rate limit); the arm falls through to SearXNG,
      # matching the discovery stack's precedence.
      MockBraveClient.put_response({:error, :rate_limited})

      MockSearxngClient.put_response(
        {:ok, [%{title: "Fallback Review", url: "https://93.184.216.34/fb", description: "snip"}]}
      )

      MockFetcher.put("https://93.184.216.34/fb", {:ok, @html})

      sources = PublicSources.retrieve("debt society book")

      assert [%{url: "https://93.184.216.34/fb", title: "Fallback Review"}] =
               Enum.map(sources, &Map.take(&1, [:url, :title]))
    end

    test "returns [] when every fetch fails" do
      MockBraveClient.put_response(
        {:ok, [%{title: "x", url: "https://93.184.216.34/a", description: "d"}]}
      )

      MockFetcher.put("https://93.184.216.34/a", {:error, :timeout})
      assert PublicSources.retrieve("q") == []
    end

    test "drops a source whose extracted text is below the min-text floor" do
      MockBraveClient.put_response(
        {:ok, [%{title: "x", url: "https://93.184.216.34/a", description: "d"}]}
      )

      MockFetcher.put(
        "https://93.184.216.34/a",
        {:ok, "<html><body><article><p>too short</p></article></body></html>"}
      )

      assert PublicSources.retrieve("q") == []
    end
  end
end
