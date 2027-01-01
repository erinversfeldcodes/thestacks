defmodule Stacks.WritingAssistant.PublicSources.ReqFetcherTest do
  @moduledoc """
      Exercises the REAL public-source fetcher — its request options and its
      response handling — rather than the mock the rest of the suite uses.

      This test exists because the fetcher shipped broken: it set both `:finch`
      and `:connect_options`, which Req rejects at request time, so EVERY live
      fetch errored and the public-source arm always returned `[]` — while every
      mocked test stayed green. The option invariant below is the direct guard;
      the `Req.Test` cases exercise the status/content-type/size handling.
  """
  use ExUnit.Case, async: false

  alias Stacks.WritingAssistant.PublicSources.ReqFetcher

  setup do
    prev = Application.get_env(:core, :public_source_req_transport)
    Application.put_env(:core, :public_source_req_transport, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      if prev,
        do: Application.put_env(:core, :public_source_req_transport, prev),
        else: Application.delete_env(:core, :public_source_req_transport)
    end)

    :ok
  end

  test "production request options never pair :finch with :connect_options (the bug this guards)" do
    # The default (no test override) is the production transport.
    Application.delete_env(:core, :public_source_req_transport)
    opts = ReqFetcher.req_options("https://example.test/")

    assert Keyword.get(opts, :finch) == Stacks.Finch

    refute Keyword.has_key?(opts, :connect_options),
           "pairing :finch with :connect_options makes Req reject every request"
  end

  test "a 200 text/html response returns the body" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "<html><body>a review of debt</body></html>")
    end)

    assert {:ok, "<html><body>a review of debt</body></html>"} =
             ReqFetcher.fetch("https://example.test/review")
  end

  test "a non-HTML 200 is rejected (never fed to the extractor)" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/pdf")
      |> Plug.Conn.send_resp(200, "%PDF-1.7")
    end)

    assert {:error, :not_html} = ReqFetcher.fetch("https://example.test/paper.pdf")
  end

  test "a non-200 status is an error, not a body" do
    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 404, "nope") end)

    assert {:error, {:status, 404}} = ReqFetcher.fetch("https://example.test/missing")
  end
end
