defmodule Stacks.Discovery.BraveClientTest do
  # async: false — the handle_response tests below melt and reset the GLOBAL
  # :brave_fuse, which other suites consult.
  use Core.DataCase, async: false

  import ExUnit.CaptureLog

  alias Stacks.Discovery.BraveClient

  describe "BraveClient.increment_daily_counter/0 — the daily budget counter" do
    setup do
      :persistent_term.erase({BraveClient, :daily_counter})
      on_exit(fn -> :persistent_term.erase({BraveClient, :daily_counter}) end)
      :ok
    end

    test "does not crash on the first call in a fresh node" do
      assert BraveClient.increment_daily_counter() == :ok

      assert {_date, counter} =
               :persistent_term.get({BraveClient, :daily_counter}),
             "the first call must CREATE the counter, not assume one exists"

      assert :counters.get(counter, 1) == 1
    end

    test "counts successive calls in the same day" do
      for _ <- 1..3, do: BraveClient.increment_daily_counter()
      {_date, counter} = :persistent_term.get({BraveClient, :daily_counter})
      assert :counters.get(counter, 1) == 3
    end

    test "starts a new count when the stored date is not today" do
      stale = :counters.new(1, [:atomics])
      :counters.add(stale, 1, 199)
      yesterday = Date.add(Date.utc_today(), -1)
      :persistent_term.put({BraveClient, :daily_counter}, {yesterday, stale})

      assert BraveClient.increment_daily_counter() == :ok

      {date, counter} = :persistent_term.get({BraveClient, :daily_counter})
      assert date == Date.utc_today()

      assert :counters.get(counter, 1) == 1,
             "yesterday's 199 calls were carried into today's budget"
    end
  end

  # Brave answers every request gzip-encoded (we advertise Accept-Encoding),
  # error bodies included — the shape that hid "credits exhausted" in a byte
  # list across two CI runs.
  defp gzip_response(status, text) do
    {:ok,
     %Finch.Response{
       status: status,
       body: :zlib.gzip(text),
       headers: [{"content-encoding", "gzip"}]
     }}
  end

  describe "handle_response/1 — the status→outcome policy" do
    setup do
      :fuse.reset(:brave_fuse)
      on_exit(fn -> :fuse.reset(:brave_fuse) end)
      :ok
    end

    test "402 returns :quota_exhausted, never dumps the body, and melts until the fuse blows" do
      response = gzip_response(402, ~s({"detail":"account credits exhausted"}))

      log =
        capture_log(fn ->
          assert {:error, :quota_exhausted} = BraveClient.handle_response(response)
        end)

      assert log =~ "credits exhausted (402)"
      refute log =~ "<<", "the raw gzip byte list leaked into the log"

      # A 402 holds for the rest of the billing month, so repeated ones must
      # BLOW the fuse: callers then fast-fail to the SearXNG fallback instead
      # of each paying a doomed round trip per call. The standard spec
      # tolerates 5 melts in 60s and blows on the 6th.
      capture_log(fn ->
        for _ <- 1..5, do: BraveClient.handle_response(response)
      end)

      assert {:error, :circuit_open} = BraveClient.search("any query at all")
    end

    test "an unexpected status logs the DECODED, truncated body and leaves the fuse closed" do
      log =
        capture_log(fn ->
          assert {:error, {:unexpected_status, 401}} =
                   BraveClient.handle_response(gzip_response(401, ~s({"detail":"bad token"})))
        end)

      assert log =~ "bad token", "the gzip body was not decoded for the log line"
      refute log =~ "<<", "the raw gzip byte list leaked into the log"

      assert :ok = :fuse.ask(:brave_fuse, :sync),
             "a deterministic 4xx must not melt the circuit"
    end
  end
end
