defmodule Stacks.WritingAssistant.CraftKnowledge do
  @moduledoc """
      Ecto schema for op.craft_knowledge — the SHARED, platform-curated craft
      corpus the assistant grounds in and cites for EVERY user (§4e).
      Each row is one embedded chunk of a craft source, carrying the citation
      metadata a craft-grounded turn links back to.

      HAND-WRITTEN, not proto.sync-generated: it carries the Cloak-encrypted
      `embedding` / `chunk_text` columns that proto cannot express. There is
      deliberately NO proto message and NO proto/persisted.exs entry — these rows
      are internal retrieval substrate, never serialised on the wire (the ingest
      endpoint speaks ad-hoc JSON, like the §4a corpus import does). Keep the
      fields in step with the migration by hand.

      ⛔ GDPR: SHARED, NON-personal PLATFORM CONTENT. There is deliberately NO
      user_id column — so erasure PRESERVES this table (a load-bearing invariant:
      `GDPR.Deletion.delete_user_data/1` reaches rows through the op.users FK
      graph, and this table has no edge to it) and it is absent from
      `GDPR.Export` (it is not a user's data).

      ⛔ CONFIDENTIAL IP — ENCRYPTED AT REST (amended 2026-12-11). The owner ruled
      craft content is the owner's CONFIDENTIAL IP, so — mirroring the per-user
      §4a op.embeddings — the vector (`Stacks.EncryptedVector`) and the chunk text
      (`Stacks.EncryptedBinary`) are Cloak AES-GCM-encrypted at rest; a DB leak
      yields ciphertext, not the craft content. This is confidentiality OF THE
      OWNER'S IP, NOT per-user privacy: the table stays platform-scoped (no
      user_id), outside the per-user erasure path and a user's export. Only the
      citation metadata (`source_title` / `source_ref` / `chunk_index` /
      `char_start` / `char_end`) stays PLAINTEXT — it is the citation shown to the
      reader.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @schema_prefix "op"
  @type t :: %__MODULE__{}

  schema "craft_knowledge" do
    field :source_title, :string
    field :source_ref, :string
    field :chunk_index, :integer
    field :char_start, :integer
    field :char_end, :integer
    field :chunk_text, Stacks.EncryptedBinary
    field :embedding, Stacks.EncryptedVector
    field :model, :string
    field :embedding_version, :integer

    timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
  end
end
