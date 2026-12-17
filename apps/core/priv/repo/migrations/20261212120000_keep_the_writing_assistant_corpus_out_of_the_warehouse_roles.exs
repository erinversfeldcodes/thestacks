defmodule Core.Repo.Migrations.KeepTheWritingAssistantCorpusOutOfTheWarehouseRoles do
  @moduledoc """
      `op.embeddings` — the per-user writing-assistant corpus — was readable by
      `stacks_dbt` and `stacks_readonly`, contrary to the documented posture that
      the writing-assistant tables are never a warehouse source.

      WHY IT SLIPPED THROUGH. The table was created (2026-07-13) while
      `create_db_roles` still carried `ALTER DEFAULT PRIVILEGES IN SCHEMA op GRANT
      SELECT … TO stacks_dbt`, so `op.embeddings` inherited that SELECT at birth,
      and `stacks_readonly` likewise holds the schema-wide SELECT it was granted.
      The default privilege was later revoked (`stop_auto_granting_new_op_tables_to_dbt`,
      2026-11-24), so every writing-assistant table created AFTER it —
      `op.imported_works`, `op.corpus_annotations`,
      `op.assistant_conversation_turns`, `op.craft_knowledge` — is already
      unreadable by `stacks_dbt`/`stacks_readonly`. `op.embeddings` is the one that
      predates the revoke and kept the grant.

      ⛔ WHY THIS IS A GAP, not cosmetics. `op.embeddings` is PERSONAL,
      user-scoped data (the §4b moduledoc, and `create_assistant_conversation_turns`
      which records "default privileges on new op tables to stacks_dbt are already
      revoked", and `create_craft_knowledge` which grants only `stacks_app` "so a
      new op table is not warehouse-readable by accident", all document the
      intent). The sensitive columns are Cloak-encrypted, but the PLAINTEXT
      metadata — `user_id`, `source_type`, `source_id`, content timestamps, chunk
      counts — reveals the existence and shape of a reader's private corpus to the
      warehouse/analytics roles. No dbt model or warehouse source reads
      `op.embeddings` (verified: nothing under `dbt/` references it), so the grant
      has no consumer to break — it is a pure least-privilege leftover.

      This revokes it, so the whole writing-assistant family holds the same
      posture: only `stacks_app` touches it, and it never reaches the warehouse.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'stacks_dbt') THEN
        REVOKE ALL PRIVILEGES ON op.embeddings FROM stacks_dbt;
      END IF;
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'stacks_readonly') THEN
        REVOKE ALL PRIVILEGES ON op.embeddings FROM stacks_readonly;
      END IF;
    END $$;
    """)
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'stacks_dbt') THEN
        GRANT SELECT ON op.embeddings TO stacks_dbt;
      END IF;
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'stacks_readonly') THEN
        GRANT SELECT ON op.embeddings TO stacks_readonly;
      END IF;
    END $$;
    """)
  end
end
