defmodule Stacks.AI.ModalLLMClient do
  @moduledoc """
      Text-LLM client for the Modal-served open model (Qwen2.5-32B) that replaces
      the Together AI path for source scoring, book association, and the
      writing-assistant eval judge. See `docs/ai-inference.md`.

      It implements the SAME `complete/2` behaviour the Together client does, so it
      drops into `:together_client` and `:assistant_judge_client` without touching
      a caller. The served model's NAME is `TogetherClient.model/0` (config
      `:together_model`), which a deployment sets to the model this Modal app
      actually serves — so the logged `op.llm_call_log.model` matches what ran.

      Unlike the interactive `ModalDialogueClient` there is NO circuit breaker and
      NO warming/countdown path: these are batch callers (an Oban worker, a
      per-deploy eval) that can wear a full cold start and whose retries Oban
      already backs off. Budget-gated and cost-recorded exactly as the dialogue
      and vision Modal clients are, so a call that reaches Modal is charged
      whether or not its answer parses.
  """

  @behaviour Stacks.AI.TogetherClientBehaviour

  alias Stacks.AI.Budget
  alias Stacks.Costs

  @path "/complete"
  @default_max_tokens 512

  # A Modal-served completion can pay a cold start before it generates (a 32B at
  # 4-bit, snapshot-restored), so the ceiling bounds a hung call, not latency.
  @receive_timeout_ms 300_000

  @impl true
  @spec complete(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def complete(prompt, opts \\ []) when is_binary(prompt) do
    with :ok <- check_budget() do
      request(prompt, opts)
    end
  end

  defp check_budget do
    case Budget.check_budget(:modal) do
      :ok -> :ok
      {:error, _limit} -> {:error, :budget_exceeded}
    end
  end

  @doc false
  # Public so the HMAC header shape and the body can be asserted without the
  # transport, the same seam the dialogue/vision clients expose.
  @spec build_request(String.t(), keyword()) :: Finch.Request.t()
  def build_request(prompt, opts) do
    body =
      Jason.encode!(%{
        prompt: prompt,
        max_tokens: Keyword.get(opts, :max_tokens, @default_max_tokens)
      })

    Finch.build(
      :post,
      base_url() <> @path,
      [{"content-type", "application/json"}, {"X-Internal-Token", auth_token("POST", @path)}],
      body
    )
  end

  defp request(prompt, opts) do
    result =
      build_request(prompt, opts)
      |> Finch.request(Stacks.Finch,
        receive_timeout: @receive_timeout_ms,
        request_timeout: @receive_timeout_ms
      )

    # Charged regardless of outcome, mirroring the vision/dialogue clients: a
    # request that reached Modal ran a container and cost GPU time whether or not
    # its answer parsed.
    record_cost()

    case result do
      {:ok, %Finch.Response{status: 200, body: resp_body}} -> parse_success(resp_body)
      {:ok, %Finch.Response{status: status, body: resp_body}} -> parse_error(status, resp_body)
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_success(resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"text" => text}} when is_binary(text) -> {:ok, String.trim(text)}
      {:ok, _other} -> {:error, :unexpected_response}
      {:error, _decode_error} -> {:error, :undecodable_response}
    end
  end

  # The error field is a service-side message, not model content, so it may be
  # surfaced in the reason — never logged, keeping the "no body in a log" rule
  # simple to audit.
  defp parse_error(status, resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"error" => message}} when is_binary(message) ->
        {:error, {:llm_service_error, status, message}}

      _ ->
        {:error, {:llm_service_error, status}}
    end
  end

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
    Application.fetch_env!(:core, :llm_service_url)
  end
end
