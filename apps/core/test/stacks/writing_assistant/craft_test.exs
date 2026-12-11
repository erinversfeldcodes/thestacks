defmodule Stacks.WritingAssistant.CraftTest do
  @moduledoc """
      The SHARED craft-knowledge store (§4e) and its ingestion.

      Two things are proven here: that ingest extracts → chunks → embeds → stores
      like the §4a corpus import, AND the classification crux of this feature —
      that the store is PLATFORM content, not per-user PII: no user column, stored
      in the CLEAR (not Cloak-encrypted), and untouched by per-user erasure.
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
      assert length(Pgvector.to_list(row.embedding)) == 1024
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

  describe "data classification — PLATFORM content, not per-user PII (§4e)" do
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

    test "chunk text and vector are stored in the CLEAR, not Cloak-encrypted" do
      {:ok, _} = Craft.ingest_document("Plaintext Proof", @content, "txt")

      # Read the RAW columns. A Cloak-encrypted column (as the per-user §4a
      # op.embeddings uses) would read back as opaque bytea ciphertext; these
      # read back as the plaintext span and a real pgvector literal.
      {:ok, %{rows: [[chunk_text, embedding_text]]}} =
        Repo.query("""
        SELECT chunk_text, embedding::text
        FROM op.craft_knowledge
        WHERE source_title = 'Plaintext Proof'
        LIMIT 1
        """)

      assert is_binary(chunk_text)
      assert chunk_text =~ "summer's day", "chunk text must be readable plaintext, not ciphertext"

      assert String.starts_with?(embedding_text, "["),
             "the embedding must be a real plaintext vector, not encrypted bytea"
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
