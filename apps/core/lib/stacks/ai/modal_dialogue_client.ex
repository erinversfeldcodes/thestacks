defmodule Stacks.AI.ModalDialogueClient do
  @moduledoc """
      HTTP client for the Modal-served writing-assistant DIALOGUE model.

      Wire contract:

        * `POST {dialogue_service_url}/respond`
        * `content-type: application/json` and the timestamp-HMAC
          `X-Internal-Token` — the SAME scheme as `Stacks.AI.Client`:
          `<unix_ts>.<HMAC-SHA256(secret, "<ts>.POST./respond")>`, secret in
          `VISION_HMAC_SECRET`.
        * Request body `{"prompt": <str>, "max_tokens": <int>, "user_id": <str|null>}`.
        * `200` → `{"text": <str>}`; any non-200 → `{"error": <str>}`.

      Swappable via `config :core, :dialogue_client` (this vs
      `Stacks.AI.TogetherClient`, the default, vs `MockDialogueClient` in
      `:test`). The seam exists because the dialogue turns run on their OWN
      serverless model, metered under the existing `:modal` provider — the
      association worker and the source-scoring job keep Together.

      ⛔ THE PROMPT AND THE RESPONSE NEVER REACH A LOG. The prompt carries chunks
      of the author's private corpus and the response is a paraphrase of it; §4b
      keeps that text out of logs, traces, caches and the warehouse. So no
      `Logger` line in this module echoes the prompt, the response, or a decoded
      body — a failure is surfaced as a tagged tuple carrying at most the HTTP
      status, never the content.
  """

  @behaviour Stacks.AI.DialogueClientBehaviour

  alias Stacks.AI.Budget
  alias Stacks.Costs

  @path "/respond"

  @default_max_tokens 256

  # Its own circuit breaker (separate Modal app = separate fuse). A sustained
  # outage opens it, so turns fast-fail with `:circuit_open` instead of each one
  # paying a transport timeout; `Stacks.CircuitBreakers.probe_dialogue/0` closes
  # it again when the front door's `/health` recovers.
  @fuse_name :dialogue_fuse

  # A Modal-served completion can pay a cold-start before it generates, so the
  # ceiling is generous — this is a bound on a hung call, not a latency budget.
  @receive_timeout_ms 300_000

  @impl true
  @spec complete(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def complete(prompt, opts \\ []) when is_binary(prompt) do
    # Fast-fail an open circuit before spending anything. Then the budget check,
    # mirroring `Stacks.AI.Client`: the generation step the writing assistant
    # documents as "budget-gated" must still refuse over budget once the
    # dialogue is served from Modal. Both are distinct, non-retryable reasons.
    with :ok <- check_fuse(),
         :ok <- check_budget() do
      request(prompt, opts)
    end
  end

  defp check_fuse do
    case :fuse.ask(@fuse_name, :sync) do
      :ok -> :ok
      :blown -> {:error, :circuit_open}
      # Not installed (e.g. a unit test without the breaker supervisor) — treat
      # as closed rather than failing on absent infrastructure.
      {:error, :not_found} -> :ok
    end
  end

  defp check_budget do
    case Budget.check_budget(:modal) do
      :ok -> :ok
      {:error, _limit} -> {:error, :budget_exceeded}
    end
  end

  @doc false
  # Public so the HMAC header shape and the body can be asserted without going
  # through the transport — the same seam `Stacks.AI.Client.build_vision_request/2`
  # exposes for exactly that reason.
  @spec build_request(String.t(), keyword()) :: Finch.Request.t()
  def build_request(prompt, opts) do
    body =
      Jason.encode!(%{
        prompt: prompt,
        max_tokens: Keyword.get(opts, :max_tokens, @default_max_tokens),
        user_id: Keyword.get(opts, :user_id)
      })

    Finch.build(
      :post,
      base_url() <> @path,
      [{"content-type", "application/json"}, {"X-Internal-Token", auth_token("POST", @path)}],
      body
    )
  end

  defp request(prompt, opts) do
    req = build_request(prompt, opts)

    result =
      Finch.request(req, Stacks.Finch,
        receive_timeout: @receive_timeout_ms,
        request_timeout: @receive_timeout_ms
      )

    # ⛔ CHARGED REGARDLESS OF OUTCOME, mirroring the vision client: a request
    # that reached Modal ran a container and cost GPU time whether or not its
    # answer could be parsed. Charging only on success would make a failing call
    # free, which is the direction that under-counts the ledger the budget guard
    # compares against.
    record_cost()

    case result do
      {:ok, %Finch.Response{status: 200, body: resp_body}} ->
        parse_success(resp_body)

      {:ok, %Finch.Response{status: status, body: resp_body}} when status >= 500 ->
        # The front door answered but the GPU dispatch failed. One is a blip;
        # sustained 5xx is an outage, so melt — five within the window opens the
        # circuit and subsequent turns fast-fail as unavailable.
        Stacks.CircuitBreakers.melt(@fuse_name)
        parse_error(status, resp_body)

      {:ok, %Finch.Response{status: status, body: resp_body}} ->
        # A 4xx is a DETERMINISTIC request error (HMAC clock-skew → 401, an
        # over-long prompt → 400). It will not pass on retry and is not an
        # outage, so it must NOT melt — a repeated bad request opening the
        # circuit would take the assistant down for EVERY user. Parse it (the
        # reason still surfaces) but leave the fuse closed. Mirrors the vision
        # client, which melts only on transient/5xx, not deterministic 4xx.
        parse_error(status, resp_body)

      {:error, reason} ->
        # Unreachable front door (transport error / timeout) — an outage. Melt.
        Stacks.CircuitBreakers.melt(@fuse_name)
        {:error, reason}
    end
  end

  defp parse_success(resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"text" => text}} when is_binary(text) ->
        {:ok, String.trim(text)}

      # A 200 whose body is not the agreed shape. The decoded body may contain
      # the response text, so it is NOT put in the returned reason or a log.
      {:ok, _other} ->
        {:error, :unexpected_response}

      {:error, _decode_error} ->
        {:error, :undecodable_response}
    end
  end

  # The error field is a service-side message, not corpus content, so it may be
  # surfaced in the reason — but it is never logged, to keep this module's "no
  # body in a log" rule simple to audit.
  defp parse_error(status, resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"error" => message}} when is_binary(message) ->
        {:error, {:dialogue_service_error, status, message}}

      _ ->
        {:error, {:dialogue_service_error, status}}
    end
  end

  # ⚖️ The same base-per-call figure the vision client charges, read from the
  # one place that owns the price (`Costs`) and overridable by the same config
  # key, so the dialogue path does not introduce a second opinion about what a
  # Modal call costs.
  defp record_cost do
    micro_cents =
      Application.get_env(
        :core,
        :modal_budget_base_micro_cents_per_call,
        Costs.modal_budget_base_micro_cents_per_call()
      )

    Budget.record_cost(:modal, micro_cents)
  end

  defp auth_token(method, path) do
    ts = System.os_time(:second) |> Integer.to_string()
    secret = Application.fetch_env!(:core, :vision_hmac_secret)
    message = "#{ts}.#{method}.#{path}"
    sig = :crypto.mac(:hmac, :sha256, secret, message) |> Base.encode16(case: :lower)
    "#{ts}.#{sig}"
  end

  defp base_url do
    Application.fetch_env!(:core, :dialogue_service_url)
  end
end
