defmodule Core.Repo.Migrations.CreateCraftKnowledge do
  @moduledoc """
      The SHARED craft-knowledge store (§4e): a platform-curated body of
      writing-craft material the assistant grounds in and CITES for every user.
      A third retrieval arm beside the per-user corpus (§4a) and the public web
      (§4c).

      ⛔ DATA CLASS — PLATFORM CONTENT, NOT per-user personal data. This is the
      owner's craft material, deliberately shared and identical for everyone, so:

        * NO `user_id` (nor any user-referencing column): it is keyed to the
          PLATFORM, not a person. It is therefore outside the erasure FK graph
          entirely — `GDPR.Deletion.delete_user_data/1` never touches it — and
          outside `GDPR.Export` (it is not the user's data to export).
        * NOT Cloak-encrypted. Unlike `op.embeddings` (§4a, per-user, the most
          sensitive text the platform holds, encrypted at rest), craft content is
          shared platform IP; the vector and chunk text are stored in the CLEAR,
          exactly like the shared `op.book_content_chunks` corpus. A plaintext
          vector being a near-copy of its source is a privacy concern only for a
          user's private writing — this content is published-for-all by design.

      Hand-written, like `op.embeddings` / `op.book_content_chunks`: proto.sync
      cannot express `vector(1024)`, so there is a plain Ecto schema
      (`Stacks.WritingAssistant.CraftKnowledge`) and no proto message / manifest
      entry — the rows are internal retrieval substrate, never on the wire.

      Indexed on INGEST (owner adds/revises content), never on deploy (§4e): a
      deploy reads the store, it does not re-embed it — hence the persistent HNSW
      index built here, the shared-corpus posture, not the per-user in-app kNN.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    execute("CREATE EXTENSION IF NOT EXISTS vector")

    create table(:craft_knowledge, prefix: "op", primary_key: false) do
      add :id, :binary_id, primary_key: true

      # Citation metadata — what a craft-grounded turn cites back to.
      add :source_title, :text, null: false
      add :source_ref, :text
      add :chunk_index, :integer, null: false
      # Span provenance so a cited span is honest (mirrors op.embeddings).
      add :char_start, :integer
      add :char_end, :integer

      # The craft prose chunk, PLAINTEXT — shared platform content, not PII.
      add :chunk_text, :text, null: false

      # The model that actually produced the vector, so a re-embed under a new
      # model is a coexisting fact rather than a silent overwrite (the
      # model-identity lesson, mirrored from op.embeddings).
      add :model, :text
      add :embedding_version, :integer

      timestamps(type: :timestamptz)
    end

    # PLAINTEXT vector(1024), bge-m3 — mirrors op.book_content_chunks (shared,
    # non-personal), NOT op.embeddings' Cloak-encrypted vector (per-user).
    execute("ALTER TABLE op.craft_knowledge ADD COLUMN embedding vector(1024)")

    create index(:craft_knowledge, [:source_title], prefix: "op")

    # Persistent ANN index: this is shared platform content, so there is no
    # at-rest objection to an index over it (contrast §4b.2's vector-only,
    # no-index posture for the ENCRYPTED per-user corpus). Built on ingest.
    execute("""
    -- squawk-ignore require-concurrent-index-creation
    CREATE INDEX craft_knowledge_embedding_hnsw_idx ON op.craft_knowledge USING hnsw (embedding vector_cosine_ops)
    """)

    # GRANTs set EXPLICITLY, not left to the op default-privilege (local tests
    # run as superuser and bypass grants, so a missing grant would ship green):
    #   * stacks_app reads (the assistant at query time) and writes (the owner's
    #     ingest, which runs through the app) — full CRUD.
    #   * stacks_dbt is deliberately NOT granted: this store is not a warehouse
    #     source, and the op default-privilege for stacks_dbt was revoked so a
    #     new op table is not warehouse-readable by accident.
    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'stacks_app') THEN
        GRANT SELECT, INSERT, UPDATE, DELETE ON op.craft_knowledge TO stacks_app;
      END IF;
    END $$;
    """)
  end

  def down do
    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'stacks_app') THEN
        REVOKE ALL PRIVILEGES ON op.craft_knowledge FROM stacks_app;
      END IF;
    END $$;
    """)

    drop table(:craft_knowledge, prefix: "op")
  end
end
