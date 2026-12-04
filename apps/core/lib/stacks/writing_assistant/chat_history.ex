defmodule Stacks.WritingAssistant.ChatHistory do
  @moduledoc """
      Persisting and restoring a draft's writing-assistant conversation, so a
      reader who leaves a draft and comes back sees the chat they had about it.

      The turns are `ConversationTurn` rows — `prompt`/`response` encrypted at
      rest and decrypted on read for the owner inside `Scope.with_user/2`. See
      `ConversationTurn` for the §4b reversal this enables. Recording is
      best-effort: a failure to persist history never changes the turn the
      reader just saw.
  """

  require Logger

  import Ecto.Query

  alias Core.Repo
  alias Stacks.Scope
  alias Stacks.WritingAssistant.ConversationTurn

  @doc """
      Persist one answered turn for a draft. `prompt` is the author's message
      and `result` is the map `Assistant.respond/3` returns. Best-effort:
      returns `{:ok, turn}` or `:error`, never raises.
  """
  @spec record(binary(), binary(), String.t(), map()) :: {:ok, ConversationTurn.t()} | :error
  def record(user_id, post_id, prompt, result) do
    Scope.with_user(user_id, fn ->
      %ConversationTurn{}
      |> ConversationTurn.changeset(%{
        user_id: user_id,
        post_id: post_id,
        turn_index: next_index(user_id, post_id),
        prompt: prompt,
        response: result.response,
        grounded: Map.get(result, :grounded),
        grounded_source: label(Map.get(result, :grounded_source)),
        refused: label(Map.get(result, :refused)),
        public_sources: %{"items" => Map.get(result, :public_sources, [])}
      })
      |> Repo.insert()
    end)
  rescue
    error ->
      Logger.warning("ChatHistory.record failed, history not persisted: #{inspect(error)}")
      :error
  end

  @doc "The caller's conversation for one draft, oldest turn first, decrypted."
  @spec list_for_post(binary(), binary()) :: [ConversationTurn.t()]
  def list_for_post(user_id, post_id) do
    Scope.with_user(user_id, fn ->
      Repo.all(
        from(t in ConversationTurn,
          where: t.user_id == ^user_id and t.post_id == ^post_id,
          order_by: [asc: t.turn_index]
        )
      )
    end)
  end

  defp next_index(user_id, post_id) do
    Repo.one(
      from(t in ConversationTurn,
        where: t.user_id == ^user_id and t.post_id == ^post_id,
        select: count(t.id)
      )
    ) || 0
  end

  defp label(nil), do: nil
  defp label(value) when is_atom(value), do: Atom.to_string(value)
  defp label(value) when is_binary(value), do: value
end
