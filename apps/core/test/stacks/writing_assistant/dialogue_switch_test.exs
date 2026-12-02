defmodule Stacks.WritingAssistant.DialogueSwitchTest do
  @moduledoc """
      The dialogue seam is config-selected. `Assistant` routes a turn's
      generation through `Application.get_env(:core, :dialogue_client, …)`, whose
      DEFAULT is `Stacks.AI.TogetherClient` — so Together's other callers stay
      put — and whose value a deploy overrides to the Modal client.

      ⚠️ MUTATION PROBE: the "default is Together" test is the one that pins the
      fallback. Flip the default in `Assistant`'s `dialogue_client/0` to the
      Modal client and this test reds, because generation then leaves via the
      Modal transport (which no server answers in test) and never reaches the
      Together mock.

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

  test "with :dialogue_client unset, generation routes to the DEFAULT (Together)" do
    # The fallback path: no :dialogue_client configured, so Assistant resolves
    # TogetherClient, which in :test delegates to MockTogetherClient.
    Application.delete_env(:core, :dialogue_client)

    user = insert(:user)

    assert {:ok, _result} = Assistant.respond(user.id, "What were the moors like at dawn?")

    assert MockTogetherClient.sent() != [],
           "the default dialogue client must be TogetherClient — generation did not reach the " <>
             "Together seam, so the fallback in Assistant.dialogue_client/0 is no longer Together"

    assert MockDialogueClient.sent() == [],
           "the Modal client must NOT be reached on the default path"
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

    assert [{:complete, _prompt, opts}] = MockDialogueClient.sent()
    assert Keyword.get(opts, :model) == Assistant.dialogue_model()
    assert Keyword.get(opts, :user_id) == user.id
  end
end
