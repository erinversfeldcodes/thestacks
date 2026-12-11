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

      ⛔ CONFIDENTIAL IP — ENCRYPTED AT REST (amended 2026-12-11). The owner ruled
      craft content is the owner's CONFIDENTIAL IP, not merely shared-non-secret.
      So this store now MIRRORS the per-user `op.embeddings` (§4b.2) at-rest
      posture: `chunk_text` and the vector are Cloak AES-GCM-encrypted (bytea),
      so a DB/backup/branch leak reads ciphertext, not the craft content. This is
      confidentiality OF THE OWNER'S IP, NOT per-user privacy — the table stays
      platform-scoped (no `user_id`), so erasure still preserves it and it is
      still absent from a user's export.

      Only the CITATION METADATA stays PLAINTEXT (`source_title` / `source_ref` /
      `chunk_index` / `char_start` / `char_end`): it is the citation shown back to
      the reader when a turn grounds in a craft principle.

      Hand-written, like `op.embeddings`: a plain Ecto schema
      (`Stacks.WritingAssistant.CraftKnowledge`) and no proto message / manifest
      entry — the rows are internal retrieval substrate, never on the wire.

      NO ANN index (§4b.2): an index over ciphertext buys nothing, and an index
      over plaintext is the leak the encryption exists to prevent. Retrieval
      decrypts the craft vectors and scores them in app memory (in-app kNN),
      exactly as the encrypted per-user corpus does. The trade is that kNN
      brute-forces the whole craft library per query — fine for a bounded owner
      library, a scale concern to revisit if it grows large.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    create table(:craft_knowledge, prefix: "op", primary_key: false) do
      add :id, :binary_id, primary_key: true

      # Citation metadata — PLAINTEXT: it is the citation shown to the reader.
      add :source_title, :text, null: false
      add :source_ref, :text
      add :chunk_index, :integer, null: false
      # Span provenance so a cited span is honest (mirrors op.embeddings).
      add :char_start, :integer
      add :char_end, :integer

      # ⛔ Cloak-encrypted (bytea), AES-GCM: the craft prose chunk and the
      # serialized float32 vector. A plaintext vector is a near-complete copy of
      # its source, so a DB leak must yield ciphertext — the owner's craft IP
      # stays confidential at rest, mirroring the per-user §4a op.embeddings.
      add :chunk_text, :binary, null: false
      add :embedding, :binary, null: false

      # The model that actually produced the vector, so a re-embed under a new
      # model is a coexisting fact rather than a silent overwrite (the
      # model-identity lesson, mirrored from op.embeddings).
      add :model, :text
      add :embedding_version, :integer

      timestamps(type: :timestamptz)
    end

    create index(:craft_knowledge, [:source_title], prefix: "op")

    # NO ANN index: the vector is encrypted bytea now, so an index over it buys
    # nothing (contrast the pre-amendment plaintext HNSW). Retrieval decrypts the
    # craft vectors and scores them in app memory (in-app kNN), the same posture
    # §4b.2 holds for the ENCRYPTED per-user corpus.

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
