defmodule Stacks.WritingAssistant.CraftTest do
  @moduledoc """
      The SHARED craft-knowledge store (§4e) and its ingestion.

      Two things are proven here: that ingest extracts → chunks → embeds → stores
      like the §4a corpus import, AND the classification crux of this feature —
      that the store is PLATFORM content, not per-user PII (no user column,
      untouched by per-user erasure) while being the owner's CONFIDENTIAL IP,
      Cloak-encrypted at rest (chunk text + vector read as ciphertext).
  """
  use Core.DataCase, async: false

  import Stacks.Factory
  import Ecto.Query

  alias Core.Repo
  alias Stacks.GDPR.Deletion
  alias Stacks.WritingAssistant.{Craft, CraftKnowledge}

  @content "the raw bytes are never persisted; the mock extractor returns a fixed text"

  describe "ingest_document/4" do
    test "extracts, chunks, embeds, and stores platform-scoped chunks + citation metadata" do
      assert {:ok, %{source_title: "On Writing Well", chunks: n}} =
               Craft.ingest_document("On Writing Well", @content, "txt", source_ref: "Zinsser")

      assert n > 0

      rows = Repo.all(from(c in CraftKnowledge, where: c.source_title == "On Writing Well"))
      assert length(rows) == n

      row = hd(rows)
      assert row.source_title == "On Writing Well"
      assert row.source_ref == "Zinsser"
      assert is_integer(row.chunk_index)
      assert row.model == "bge-m3"
      assert row.chunk_text =~ "summer's day"
      # chunk text + vector both DECRYPT on load (encrypted field types).
      assert length(row.embedding) == 1024
    end

    test "re-ingesting the same source REPLACES its chunks (idempotent), not appends" do
      {:ok, %{chunks: first}} = Craft.ingest_document("Craft", @content, "md")
      {:ok, %{chunks: second}} = Craft.ingest_document("Craft", @content, "md")

      total = Repo.aggregate(from(c in CraftKnowledge, where: c.source_title == "Craft"), :count)
      assert total == second
      assert first == second
    end

    test "a different source coexists with an existing one" do
      {:ok, _} = Craft.ingest_document("Source A", @content, "md")
      {:ok, _} = Craft.ingest_document("Source B", @content, "txt")

      titles =
        Repo.all(from(c in CraftKnowledge, distinct: true, select: c.source_title))
        |> Enum.sort()

      assert titles == ["Source A", "Source B"]
    end

    test "rejects an unsupported format and writes nothing" do
      assert {:error, {:unsupported_format, "rtf"}} = Craft.ingest_document("T", "x", "rtf")
      assert Repo.aggregate(CraftKnowledge, :count) == 0
    end
  end

  describe "list_sources/0" do
    test "lists each ingested source with its chunk count, platform-wide (no user scope)" do
      {:ok, %{chunks: n}} = Craft.ingest_document("Elements of Style", @content, "md")

      assert [%{source_title: "Elements of Style", chunk_count: ^n}] = Craft.list_sources()
    end
  end

  describe "data classification — PLATFORM content, not per-user PII, CONFIDENTIAL IP (§4e)" do
    test "op.craft_knowledge has NO user-referencing column" do
      # The crux: with no user_id (nor any *_id/*_by_id uuid), the table is
      # outside the op.users FK graph erasure walks — the deletion schema-guard's
      # scope — so it is shared platform content by construction, not a user's.
      {:ok, %{rows: rows}} =
        Repo.query("""
        SELECT a.attname
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'op' AND c.relname = 'craft_knowledge'
          AND a.attnum > 0 AND NOT a.attisdropped
        """)

      columns = List.flatten(rows)

      user_ish =
        Enum.filter(columns, fn col ->
          col == "user_id" or String.ends_with?(col, "_user_id") or
            String.ends_with?(col, "_by_id") or col in ~w(author_id owner_id actor_id)
        end)

      assert user_ish == [],
             "op.craft_knowledge carries a user-referencing column #{inspect(user_ish)} — it must " <>
               "be platform-scoped (no user), or erasure would need to reach it"
    end

    test "chunk text and vector are CIPHERTEXT at rest — Cloak-encrypted, not plaintext" do
      {:ok, _} = Craft.ingest_document("Ciphertext Proof", @content, "txt")

      # Read the RAW columns. The owner ruled craft is CONFIDENTIAL IP, so — like
      # the per-user §4a op.embeddings — these are Cloak AES-GCM bytea: the
      # plaintext span and a real pgvector literal must NOT be recoverable from
      # the stored bytes. (This is the inverse of the pre-amendment
      # plaintext-readback assertion.)
      {:ok, %{rows: [[raw_chunk, raw_embedding]]}} =
        Repo.query("""
        SELECT chunk_text, embedding
        FROM op.craft_knowledge
        WHERE source_title = 'Ciphertext Proof'
        LIMIT 1
        """)

      assert is_binary(raw_chunk)
      assert is_binary(raw_embedding)

      refute raw_chunk =~ "summer's day",
             "chunk text must be ciphertext at rest, not readable plaintext"

      refute String.printable?(raw_chunk),
             "chunk text must be opaque Cloak ciphertext, not printable plaintext"

      refute String.starts_with?(raw_embedding, "["),
             "the embedding must be encrypted bytea, not a plaintext pgvector literal"

      refute String.printable?(raw_embedding),
             "the embedding must be opaque Cloak ciphertext, not a printable vector"

      # Round-trip: the schema DECRYPTS both back to their true values, proving
      # the raw bytes above really are the encrypted form of this content.
      row =
        Repo.one!(
          from(c in CraftKnowledge, where: c.source_title == "Ciphertext Proof", limit: 1)
        )

      assert row.chunk_text =~ "summer's day"
      assert length(row.embedding) == 1024
    end

    test "per-user erasure does NOT touch the shared craft store" do
      user = insert(:user)
      {:ok, %{chunks: n}} = Craft.ingest_document("Survives Erasure", @content, "md")
      assert n > 0

      assert {:ok, _result} = Deletion.delete_user_data(user.id)

      surviving =
        Repo.aggregate(
          from(c in CraftKnowledge, where: c.source_title == "Survives Erasure"),
          :count
        )

      assert surviving == n,
             "the shared craft store is platform content and must survive a user's erasure intact"
    end
  end
end
