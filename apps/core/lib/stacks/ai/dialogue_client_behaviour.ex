defmodule Stacks.AI.DialogueClientBehaviour do
  @moduledoc "Behaviour for the writing-assistant DIALOGUE client — allows selecting the Modal-served local model or the Together default via Application env."

  @callback complete(prompt :: String.t(), opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}

  @doc """
      Best-effort pre-wake of the dialogue backend so a later turn is warm. The
      blog editor calls this when an author opens it; it must return quickly
      (it does not wait for the model to finish loading) and never raise.
  """
  @callback warmup() :: :ok | {:error, term()}
end
