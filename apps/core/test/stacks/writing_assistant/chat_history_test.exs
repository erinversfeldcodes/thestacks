defmodule Stacks.WritingAssistant.ChatHistoryTest do
  @moduledoc """
      The writing-assistant chat history (§4b reversal): turns persist, restore
      in order, decrypt for the owner, and are ENCRYPTED at rest — the raw
      columns never hold the author's prompt or the assistant's reply. Scoped to
      the caller and the draft.
  """
  use Core.DataCase, async: false

  import Stacks.Factory
  import Ecto.Query

  alias Core.Repo
  alias Stacks.WritingAssistant.{ChatHistory, ConversationTurn}

  test "record/4 persists a turn; list_for_post/2 returns them oldest-first, decrypted" do
    user = insert(:user)
    post = insert(:post, user: user)

    {:ok, _} =
      ChatHistory.record(user.id, post.id, "where do i start linking themes?", %{
        response: "What pulls you to these two books?",
        grounded: false,
        grounded_source: :public,
        public_sources: [%{title: "A Review", url: "https://example.test/r", snippet: "s"}]
      })

    {:ok, _} =
      ChatHistory.record(user.id, post.id, "which theme first?", %{
        response: "Which feels most alive in your draft?",
        grounded: true,
        grounded_source: :corpus
      })

    turns = ChatHistory.list_for_post(user.id, post.id)

    assert Enum.map(turns, & &1.prompt) ==
             ["where do i start linking themes?", "which theme first?"]

    assert hd(turns).response == "What pulls you to these two books?"
    assert hd(turns).grounded_source == "public"
    # jsonb round-trips atom keys to strings.
    [source] = hd(turns).public_sources["items"]
    assert source["url"] == "https://example.test/r"
    assert Enum.at(turns, 1).grounded_source == "corpus"
  end

  test "the prompt and response are ENCRYPTED at rest — the raw columns hold no plaintext" do
    user = insert(:user)
    post = insert(:post, user: user)
    prompt_marker = "xyzzy-prompt-marker-7"
    response_marker = "zork-response-marker-9"

    {:ok, _} = ChatHistory.record(user.id, post.id, prompt_marker, %{response: response_marker})

    # Raw bytes, no schema (no decrypt): what actually sits in the column.
    [{raw_prompt, raw_response}] =
      Repo.all(
        from(t in "assistant_conversation_turns",
          prefix: "op",
          select: {t.prompt, t.response}
        )
      )

    refute raw_prompt =~ prompt_marker, "the prompt is stored in plaintext"
    refute raw_response =~ response_marker, "the response is stored in plaintext"

    # And the owner reads it back in the clear.
    [turn] = ChatHistory.list_for_post(user.id, post.id)
    assert turn.prompt == prompt_marker
    assert turn.response == response_marker
  end

  test "list_for_post/2 is scoped to the caller AND the draft" do
    user = insert(:user)
    other = insert(:user)
    post = insert(:post, user: user)
    other_post = insert(:post, user: user)

    {:ok, _} = ChatHistory.record(user.id, post.id, "mine on this draft", %{response: "r"})

    assert ChatHistory.list_for_post(other.id, post.id) == []
    assert ChatHistory.list_for_post(user.id, other_post.id) == []
    assert length(ChatHistory.list_for_post(user.id, post.id)) == 1
  end

  test "record/4 is best-effort — a bad post_id returns :error, never raises" do
    user = insert(:user)
    assert :error = ChatHistory.record(user.id, Ecto.UUID.generate(), "p", %{response: "r"})
    assert Repo.aggregate(ConversationTurn, :count) == 0
  end
end
