defmodule Stacks.WritingAssistant.DialogueSwitchTest do
  @moduledoc """
      The dialogue seam is config-selected and has NO default. `Assistant`
      routes a turn's generation through `Application.get_env(:core,
      :dialogue_client)`, which a deploy sets to the Modal client (and `:test`
      sets to the mock). When it is unset the assistant is UNAVAILABLE — there
      is deliberately no Together/gpt-oss fallback, which was never a working
      chat path.

      ⚠️ MUTATION PROBE: the "unset is unavailable" test pins the absence of a
      fallback. Restore a default in `Assistant`'s `dialogue_client/0` (e.g.
      `Application.get_env(:core, :dialogue_client, TogetherClient)`) and this
      test reds, because `respond/3` then returns `{:ok, …}` via the fallback
      instead of `{:error, :dialogue_unavailable}`.

      async: false — these tests mutate the global `:dialogue_client` env, which
      only an async:false module may do without racing a concurrent reader.
  """
  use Core.DataCase, async: false

  import Stacks.Factory

  alias Stacks.AI.{MockDialogueClient, MockTogetherClient}
  alias Stacks.WritingAssistant.Assistant

  setup do
    original = Application.fetch_env!(:core, :dialogue_client)
    MockTogetherClient.clear()
    MockDialogueClient.clear()

    on_exit(fn ->
      Application.put_env(:core, :dialogue_client, original)
      MockTogetherClient.clear()
      MockDialogueClient.clear()
    end)

    :ok
  end

  test "with :dialogue_client unset, the assistant is UNAVAILABLE — no Together fallback" do
    # No :dialogue_client configured. There is no default, so the turn refuses
    # cleanly rather than routing to Together/gpt-oss.
    Application.delete_env(:core, :dialogue_client)

    user = insert(:user)

    refute Assistant.dialogue_available?()

    assert {:error, :dialogue_unavailable} =
             Assistant.respond(user.id, "What were the moors like at dawn?")

    assert MockTogetherClient.sent() == [],
           "an unconfigured dialogue seam must NOT fall back to Together"

    assert MockDialogueClient.sent() == [],
           "and must not reach the Modal client either"
  end

  test "config selects the dialogue client — the Modal/mock client receives the turn" do
    Application.put_env(:core, :dialogue_client, MockDialogueClient)

    user = insert(:user)

    assert {:ok, _result} = Assistant.respond(user.id, "What were the moors like at dawn?")

    assert MockDialogueClient.sent() != [],
           "a configured :dialogue_client must receive the generation call"

    assert MockTogetherClient.sent() == [],
           "config selection must route AWAY from the Together default — Together's other " <>
             "callers stay put, but the dialogue turn does not touch it"
  end

  test "the configured client is handed the dialogue model and the user id" do
    Application.put_env(:core, :dialogue_client, MockDialogueClient)

    user = insert(:user)
    {:ok, _} = Assistant.respond(user.id, "What were the moors like at dawn?")

    # Two dialogue calls on the public path: the query-planning call, then the
    # generation call. Both carry the model + user id; assert on the generation
    # call, which is the last one made.
    {:complete, _prompt, opts} = List.last(MockDialogueClient.sent())
    assert Keyword.get(opts, :model) == Assistant.dialogue_model()
    assert Keyword.get(opts, :user_id) == user.id
  end
end
