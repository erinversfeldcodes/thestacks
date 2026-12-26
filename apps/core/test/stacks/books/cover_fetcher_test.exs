defmodule Stacks.Books.CoverFetcherTest do
  use ExUnit.Case, async: true

  alias Stacks.Books.CoverFetcher

  describe "to_b64/1" do
    test "a 200 with a body base64-encodes it" do
      resp = {:ok, %Finch.Response{status: 200, body: "coverbytes", headers: []}}
      assert {:ok, b64} = CoverFetcher.to_b64(resp)
      assert Base.decode64!(b64) == "coverbytes"
    end

    test "a 200 with an empty body is an error, not an empty cover" do
      resp = {:ok, %Finch.Response{status: 200, body: "", headers: []}}
      assert {:error, {:cover_fetch_status, 200}} = CoverFetcher.to_b64(resp)
    end

    test "a non-200 status is an error carrying the status" do
      resp = {:ok, %Finch.Response{status: 404, body: "", headers: []}}
      assert {:error, {:cover_fetch_status, 404}} = CoverFetcher.to_b64(resp)
    end

    test "a transport error is wrapped" do
      assert {:error, {:cover_fetch, :econnrefused}} =
               CoverFetcher.to_b64({:error, :econnrefused})
    end
  end
end
