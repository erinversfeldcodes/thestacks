defmodule Core.Repo.Migrations.CreateAssistantConversationTurns do
  @moduledoc """
      op.assistant_conversation_turns — the author's writing-assistant CHAT
      HISTORY, so a draft's conversation is restored when they return to it.

      ⚠️ THIS DELIBERATELY REVERSES §4b FOR THE CHAT (owner ruling 2026-12-04).
      §4b keeps the author's CORPUS breach-unreadable and the diagnostic
      `op.writing_assistant_turns` text-free (hash + counts only). This table is
      different on purpose: resuming a coaching conversation requires the turns
      themselves. The reversal is bounded to the privacy machinery §4b built —
      the author's `prompt` and the assistant's `response` are
      `Stacks.EncryptedBinary` (Cloak-encrypted at rest, decrypt-on-read for the
      owner only), exactly like the corpus `note`/`title`. `grounded_source`,
      `grounded`, and `refused` are bounded labels; `public_sources` is PUBLIC
      web metadata (titles/urls), not the author's writing.

      GDPR: PERSONAL + SENSITIVE (the author's own writing-assistant exchange).
      Erased on account deletion by the `user_id` FK ON DELETE CASCADE (the
      direct-FK erasure schema-guard sees and requires this) and by the
      `post_id` cascade; purged on `writing_assistant` consent revocation by the
      writing-assistant data purge worker; included in the GDPR export (text
      decrypted). Never serialised to event_log, audit, or a dbt model — default
      privileges on new op tables to stacks_dbt are already revoked.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    create table(:assistant_conversation_turns, prefix: "op", primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :user_id, references(:users, type: :binary_id, prefix: "op", on_delete: :delete_all),
        null: false

      add :post_id,
          references(:blog_posts, type: :binary_id, prefix: "op", on_delete: :delete_all),
          null: false

      add :turn_index, :integer, null: false
      # Cloak-encrypted at rest (Stacks.EncryptedBinary in the schema): the
      # author's question and the assistant's answer, the sensitive content.
      add :prompt, :binary, null: false
      add :response, :binary, null: false
      # Bounded labels, not corpus content.
      add :grounded, :boolean
      add :grounded_source, :text
      add :refused, :text
      # PUBLIC web metadata the turn cited (title/url/snippet), not the author's
      # writing — stored as jsonb, wrapped `%{"items" => [...]}`.
      add :public_sources, :map

      timestamps(type: :timestamptz, inserted_at: :created_at)
    end

    # Index the post_id FK: Blog.delete_post/2 and account deletion both cascade
    # by post_id, and list_for_post reads by post. A user-only index is NOT added
    # — the composite below leads with user_id, so it already serves the purge
    # worker's delete-by-user and the user-FK cascade (leftmost prefix).
    create index(:assistant_conversation_turns, [:post_id], prefix: "op")

    # UNIQUE so a turn_index collision (a double-submit/retry racing next_index's
    # count(*)) fails loudly — caught by ChatHistory.record's best-effort rescue
    # — rather than storing two turns at the same index with ambiguous order.
    create unique_index(:assistant_conversation_turns, [:user_id, :post_id, :turn_index],
             prefix: "op"
           )

    create constraint(:assistant_conversation_turns, :turn_index_non_negative,
             check: "turn_index >= 0",
             prefix: "op"
           )
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    drop table(:assistant_conversation_turns, prefix: "op")
  end
end
