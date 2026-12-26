defmodule Stacks.WritingAssistant.ConversationTurn do
  @moduledoc """
      Ecto schema for op.assistant_conversation_turns — one persisted
      writing-assistant chat turn for a draft (the author's `prompt` and the
      assistant's `response`), so returning to a draft restores its
      conversation.

      ⚠️ This DELIBERATELY reverses §4b for the chat (owner ruling 2026-12-04):
      §4b keeps the corpus and the diagnostic turn log text-free, but resuming a
      coaching conversation needs the turns. The reversal stays inside §4b's
      machinery — `prompt`/`response` are Cloak-encrypted at rest
      (`Stacks.EncryptedBinary`) and decrypt on read. Reads are scoped to the
      owner by the `user_id` query predicate (see `ChatHistory`), NOT by a
      row-level-security policy — this table carries none, like the rest of the
      writing-assistant family.

      GDPR: PERSONAL + SENSITIVE, user-scoped. Erased on ACCOUNT deletion via the
      `user_id` FK (ON DELETE CASCADE, reached by `Stacks.GDPR.Deletion`), on
      `writing_assistant` CONSENT REVOCATION via
      `Stacks.Workers.WritingAssistantDataPurgeWorker`, and included in
      `Stacks.GDPR.Export` (text decrypted). `grounded`, `grounded_source` and
      `refused` are bounded labels; `public_sources` is PUBLIC web metadata.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @schema_prefix "op"
  @type t :: %__MODULE__{}

  schema "assistant_conversation_turns" do
    belongs_to :user, Stacks.Accounts.User, type: :binary_id
    field :post_id, :binary_id
    field :turn_index, :integer
    field :prompt, Stacks.EncryptedBinary
    field :response, Stacks.EncryptedBinary
    field :grounded, :boolean
    field :grounded_source, :string
    field :refused, :string
    field :public_sources, :map

    timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
  end

  @required ~w(user_id post_id turn_index prompt response)a
  @optional ~w(grounded grounded_source refused public_sources)a

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(turn, attrs) do
    turn
    |> cast(attrs, @required ++ @optional)
    |> validate_required(@required)
    |> validate_number(:turn_index, greater_than_or_equal_to: 0)
  end
end
