defmodule Stacks.AI.ModalDialogueClientTest do
  @moduledoc """
      The Modal-served writing-assistant dialogue client: the HMAC header and
      request body it puts on the wire, the 200/`{"text"}` success path trimmed,
      the non-200/`{"error"}` failure, and the budget refusal before the call.

      ⚠️ DataCase, not ExUnit.Case: `complete/2` checks and records against the
      durable spend ledger, so it needs a sandboxed connection.
  """
  use Core.DataCase, async: false

  import ExUnit.CaptureLog

  alias Stacks.AI.Budget
  alias Stacks.AI.ModalDialogueClient
  alias Stacks.AI.Spend
  alias Stacks.Costs

  @token_format ~r/\A\d+\.[0-9a-f]{64}\z/

  defp header(req, key) do
    {_, value} = Enum.find(req.headers, fn {k, _} -> k == key end)
    value
  end

  describe "build_request/2 — the wire contract" do
    test "POSTs to {dialogue_service_url}/respond with content-type json" do
      req = ModalDialogueClient.build_request("hello", [])

      assert req.method == "POST"
      assert req.path == "/respond"
      assert header(req, "content-type") == "application/json"
    end

    test "the X-Internal-Token is <timestamp>.<64 hex> and signs POST./respond with the shared secret" do
      now = System.os_time(:second)
      req = ModalDialogueClient.build_request("hello", [])
      token = header(req, "X-Internal-Token")

      assert String.match?(token, @token_format),
             "token #{inspect(token)} did not match <timestamp>.<64 hex>"

      [ts_str, sig] = String.split(token, ".", parts: 2)
      ts = String.to_integer(ts_str)
      assert abs(now - ts) <= 5, "timestamp #{ts} is not close to now #{now}"

      # ⛔ The SAME scheme as Stacks.AI.Client: message is "<ts>.POST./respond",
      # signed with the vision HMAC secret. Recomputed here so a drift in either
      # the message shape or the secret source reds.
      secret = Application.fetch_env!(:core, :vision_hmac_secret)

      expected =
        :crypto.mac(:hmac, :sha256, secret, "#{ts}.POST./respond") |> Base.encode16(case: :lower)

      assert sig == expected, "signature #{sig} did not match the POST./respond HMAC #{expected}"
    end

    test "the body carries prompt, max_tokens (default 256), a null user_id and a null system" do
      req = ModalDialogueClient.build_request("the moors at dawn", [])

      assert Jason.decode!(req.body) == %{
               "prompt" => "the moors at dawn",
               "max_tokens" => 256,
               "user_id" => nil,
               "system" => nil
             }
    end

    test "max_tokens, user_id and system are threaded from opts" do
      req =
        ModalDialogueClient.build_request("x",
          max_tokens: 64,
          user_id: "author-1",
          system: "COACHING RULES"
        )

      assert Jason.decode!(req.body) == %{
               "prompt" => "x",
               "max_tokens" => 64,
               "user_id" => "author-1",
               "system" => "COACHING RULES"
             }
    end
  end

  describe "complete/2 — against a real HTTP endpoint" do
    setup do
      original_url = Application.get_env(:core, :dialogue_service_url)
      test_pid = self()

      {:ok, server} =
        Bandit.start_link(plug: {__MODULE__.StubDialogue, test_pid}, port: 0, startup_log: false)

      {:ok, {_addr, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:core, :dialogue_service_url, "http://127.0.0.1:#{port}")

      on_exit(fn -> Application.put_env(:core, :dialogue_service_url, original_url) end)
      :ok
    end

    test "a 200 {\"text\"} is returned trimmed" do
      __MODULE__.StubDialogue.respond(200, %{"text" => "  a grounded answer  "})

      assert {:ok, "a grounded answer"} = ModalDialogueClient.complete("prompt", user_id: "u")
    end

    test "warmup/0 POSTs the wake and returns :ok on 202" do
      __MODULE__.StubDialogue.respond(202, %{"status" => "warming"})

      assert :ok = ModalDialogueClient.warmup()
    end

    test "warmup/0 surfaces a non-202 as an error, never raising" do
      __MODULE__.StubDialogue.respond(503, %{"error" => "down"})

      assert {:error, {:warmup_rejected, 503}} = ModalDialogueClient.warmup()
    end

    test "a non-200 surfaces the service error, not a crash" do
      __MODULE__.StubDialogue.respond(500, %{"error" => "model unavailable"})

      assert {:error, {:dialogue_service_error, 500, "model unavailable"}} =
               ModalDialogueClient.complete("prompt", [])
    end

    test "a 200 whose body is not the agreed shape is an error that leaks no text" do
      __MODULE__.StubDialogue.respond(200, %{"unexpected" => "shape"})

      assert {:error, :unexpected_response} = ModalDialogueClient.complete("prompt", [])
    end

    test "a successful call reaches the ledger under the :modal provider" do
      __MODULE__.StubDialogue.respond(200, %{"text" => "answer"})
      before = Spend.spent(:modal, :daily)

      assert {:ok, "answer"} = ModalDialogueClient.complete("prompt", [])

      assert Spend.spent(:modal, :daily) - before ==
               Costs.modal_budget_base_micro_cents_per_call(),
             "a dialogue call must charge the Modal base per-call to the budget ledger"
    end

    test "neither the prompt nor the response text is ever logged" do
      __MODULE__.StubDialogue.respond(200, %{"text" => "SECRET-RESPONSE-TEXT"})

      log =
        capture_log(fn ->
          ModalDialogueClient.complete("SECRET-PROMPT-TEXT carrying corpus chunks", user_id: "u")
        end)

      refute log =~ "SECRET-PROMPT-TEXT"
      refute log =~ "SECRET-RESPONSE-TEXT"
    end
  end

  describe "complete/2 — budget gate" do
    test "a spent budget refuses before the request, distinctly from a transient fault" do
      # Drive the monthly ceiling over with a single large charge, then prove the
      # call is refused rather than made. The reason is a plain atom the caller
      # can tell apart from a retryable transport error.
      limit_cents = 5_000
      Budget.record_cost(:modal, (limit_cents + 1) * 100_000)

      # No server is pointed at here; a request would fail to connect, so a
      # :budget_exceeded proves the short-circuit happened before the transport.
      assert {:error, :budget_exceeded} = ModalDialogueClient.complete("prompt", [])
    end
  end

  describe "complete/2 — the :dialogue_fuse circuit breaker" do
    setup do
      original_url = Application.get_env(:core, :dialogue_service_url)
      test_pid = self()

      {:ok, server} =
        Bandit.start_link(plug: {__MODULE__.StubDialogue, test_pid}, port: 0, startup_log: false)

      {:ok, {_addr, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:core, :dialogue_service_url, "http://127.0.0.1:#{port}")
      :fuse.reset(:dialogue_fuse)

      on_exit(fn ->
        Application.put_env(:core, :dialogue_service_url, original_url)
        :fuse.reset(:dialogue_fuse)
      end)

      :ok
    end

    test "a sustained 5xx opens the circuit; subsequent calls fast-fail with :circuit_open" do
      __MODULE__.StubDialogue.respond(503, %{"error" => "gpu unavailable"})

      # Each 5xx melts; past the standard 5/60s threshold the circuit opens and
      # further calls short-circuit before the request.
      for _ <- 1..8, do: ModalDialogueClient.complete("p", [])

      assert :blown = :fuse.ask(:dialogue_fuse, :sync)
      assert {:error, :circuit_open} = ModalDialogueClient.complete("p", [])
    end

    test "a repeated 4xx does NOT open the circuit — a deterministic client error must not melt" do
      __MODULE__.StubDialogue.respond(400, %{"error" => "bad request"})

      for _ <- 1..10, do: ModalDialogueClient.complete("p", [])

      assert :ok = :fuse.ask(:dialogue_fuse, :sync)

      # Still surfaces the service error itself, not a masquerading :circuit_open.
      assert {:error, {:dialogue_service_error, 400, "bad request"}} =
               ModalDialogueClient.complete("p", [])
    end

    test "a 503 warming is {:dialogue_warming, seconds} and does NOT open the circuit" do
      __MODULE__.StubDialogue.respond(503, %{
        "error" => "warming",
        "retry_after_seconds" => 120
      })

      assert {:error, {:dialogue_warming, 120}} = ModalDialogueClient.complete("p", [])

      # A cold start is recovery-in-progress, not an outage: repeated warming
      # must never blow the fuse (that would turn a normal cold start into an
      # outage-for-everyone).
      for _ <- 1..10, do: ModalDialogueClient.complete("p", [])
      assert :ok = :fuse.ask(:dialogue_fuse, :sync)
    end
  end

  defmodule StubDialogue do
    @moduledoc false
    # A real HTTP endpoint so the 200 and non-200 branches of complete/2 run for
    # real: the body is parsed and the charge is recorded by the code under test.
    import Plug.Conn

    def respond(status, body), do: :persistent_term.put({__MODULE__, :resp}, {status, body})

    def init(test_pid), do: test_pid

    def call(conn, _test_pid) do
      {status, body} = :persistent_term.get({__MODULE__, :resp}, {200, %{"text" => "default"}})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end
end
