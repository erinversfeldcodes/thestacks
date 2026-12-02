defmodule Stacks.AI.DialogueClientBehaviour do
  @moduledoc "Behaviour for the writing-assistant DIALOGUE client — allows selecting the Modal-served local model or the Together default via Application env."

  @callback complete(prompt :: String.t(), opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}
end
