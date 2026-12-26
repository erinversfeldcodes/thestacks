defmodule Stacks.AI.ModalLLMClientTest do
  @moduledoc """
      The Modal-served text-LLM client (judge + scoring + association): the HMAC
      header and body it puts on the wire, and the budget refusal before the call.

      ⚠️ DataCase, not ExUnit.Case: `complete/2` checks the durable spend ledger,
      so it needs a sandboxed connection.
  """
  use Core.DataCase, async: false

  alias Stacks.AI.ModalLLMClient

  @token_format ~r/\A\d+\.[0-9a-f]{64}\z/

  defp header(req, key) do
    {_, value} = Enum.find(req.headers, fn {k, _} -> k == key end)
    value
  end

  describe "build_request/2 — the wire contract" do
    test "POSTs to {llm_service_url}/complete as JSON" do
      req = ModalLLMClient.build_request("grade this", [])

      assert req.method == "POST"
      assert req.path == "/complete"
      assert header(req, "content-type") == "application/json"
    end

    test "the X-Internal-Token signs POST./complete with the shared vision HMAC secret" do
      now = System.os_time(:second)
      token = header(ModalLLMClient.build_request("grade this", []), "X-Internal-Token")

      assert String.match?(token, @token_format),
             "token #{inspect(token)} did not match <timestamp>.<64 hex>"

      [ts_str, sig] = String.split(token, ".", parts: 2)
      ts = String.to_integer(ts_str)
      assert abs(now - ts) <= 5

      secret = Application.fetch_env!(:core, :vision_hmac_secret)

      expected =
        :crypto.mac(:hmac, :sha256, secret, "#{ts}.POST./complete") |> Base.encode16(case: :lower)

      assert sig == expected, "signature did not match the POST./complete HMAC"
    end

    test "the body carries the prompt and the default max_tokens (512)" do
      req = ModalLLMClient.build_request("grade this answer", [])
      assert %{"prompt" => "grade this answer", "max_tokens" => 512} = Jason.decode!(req.body)
    end

    test "an explicit max_tokens overrides the default" do
      req = ModalLLMClient.build_request("grade this", max_tokens: 32)
      assert %{"max_tokens" => 32} = Jason.decode!(req.body)
    end
  end
end
