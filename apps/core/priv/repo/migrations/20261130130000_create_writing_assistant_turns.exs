defmodule Core.Repo.Migrations.CreateWritingAssistantTurns do
  @moduledoc """
      op.writing_assistant_turns — one row per writing-assistant chat turn, for
      replay and diagnostics.

      ⛔ NO CORPUS TEXT IS STORED, BY CONSTRUCTION. A turn's prompt and its
      retrieved spans are the author's OWN private writing; §4b of the
      architecture requires that corpus to be breach-unreadable and, explicitly,
      kept "out of logs, traces, caches, event_log, audit, warehouse". A
      diagnostic table holding a second copy of that writing — in plaintext, past
      the encrypted store — would be exactly the undeclared archive §4b forbids
      (the same reason op.llm_call_log stores a prompt HASH, never the post
      body). So this table records only what a turn DID, never what it SAID: a
      prompt hash (answers "same prompt as that one?"), the outcome, whether the
      answer was grounded, HOW MANY spans were retrieved (a count, not the text),
      the model, and the latency. The model's response is NOT stored either — it
      paraphrases the corpus, and storing it would re-introduce the archive.

      GDPR: PERSONAL (behavioural, user-scoped), but carries no corpus content.
      Erased on account deletion by the `user_id` FK ON DELETE CASCADE (the
      direct-FK erasure schema-guard sees and requires this), and purged on
      `writing_assistant` consent revocation by the writing-assistant data purge
      worker. Carries no corpus content and its rows are small. Never serialised
      to event_log, audit, or a dbt model; default privileges on new op tables to
      stacks_dbt are already revoked.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    create table(:writing_assistant_turns, prefix: "op", primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :user_id, references(:users, type: :binary_id, prefix: "op", on_delete: :delete_all),
        null: false

      add :model, :text, null: false
      # A SHA-256 of the prompt, never the prompt. Answers "was this the same
      # prompt as that one?" without keeping a copy of the author's writing.
      add :prompt_sha256, :text, null: false
      add :outcome, :text, null: false
      # Nil for a refusal or an error — the turn produced no grounded answer.
      add :grounded, :boolean
      # How many corpus spans were retrieved — a count, never the span text.
      add :span_count, :integer, null: false, default: 0
      add :latency_ms, :integer

      timestamps(type: :timestamptz, inserted_at: :created_at)
    end

    create index(:writing_assistant_turns, [:user_id], prefix: "op")
    # The retention prune scans by age.
    create index(:writing_assistant_turns, [:created_at], prefix: "op")

    create constraint(:writing_assistant_turns, :outcome_is_known,
             check:
               "outcome IN ('answered', 'refused_ghostwriting', 'refused_verbatim', 'preconditions_missing', 'llm_error')",
             prefix: "op"
           )
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    drop table(:writing_assistant_turns, prefix: "op")
  end
end
