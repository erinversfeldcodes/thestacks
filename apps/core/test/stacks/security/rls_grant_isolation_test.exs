defmodule Stacks.Security.RlsGrantIsolationTest do
  @moduledoc """
      Writing-assistant data isolation and least-privilege grants, proven under
      the REAL `stacks_app` runtime role rather than the superuser the suite
      connects as.

      ⛔ WHY THIS EXISTS. Every test here connects as `postgres`, a SUPERUSER,
      which bypasses row-level security AND holds every table privilege
      implicitly. So per-user isolation and the grants that actually protect one
      author's unpublished writing from another in production are, by default,
      exercised by NO test — a gap that has shipped real defects (an unscoped
      500, a dead right-to-erasure) behind a green suite. `Core.AppRole` drops the
      connection's role to `stacks_app` inside the sandbox transaction, so grants
      and any policies actually apply; it raises if the drop did not take, so a
      block cannot silently measure a superuser. See `Stacks.RlsEnforcementTest`
      for the bookshelf-family version of the same technique.

      ⚠️ HOW THE WRITING-ASSISTANT TABLES ISOLATE — AND A FINDING. Unlike the
      bookshelf family (`op.bookshelves`, `op.bookshelf_placements`, …), which
      carry FORCED row-level security, the writing-assistant tables
      (`op.embeddings`, `op.imported_works`, `op.corpus_annotations`,
      `op.assistant_conversation_turns`) carry NO row-level-security policy — see
      `ChatHistory` ("scoped … by the `user_id` query predicate, NOT by a
      row-level-security policy — this table carries none"). Their isolation is
      APP-LAYER ONLY: the `where user_id == ^user_id` predicate in `Retrieval` /
      `ChatHistory`. There is NO database backstop. This file proves that
      app-layer isolation holds under the real role, and proves it ANTI-VACUOUSLY:
      the same role, reading the same table WITHOUT the predicate, reaches the
      other reader's row — so the predicate is the only thing isolating, and
      dropping it would leak. That DB-level RLS is absent on these highly
      sensitive tables is a defence-in-depth gap, flagged for the owner — it is a
      finding, not a failure of this test.

      `op.craft_knowledge` is PLATFORM content (shared, no `user_id`): there is no
      per-user data to isolate, only readability by the app role, which is what
      this checks.
  """

  use Core.DataCase, async: false

  import Stacks.Factory

  alias Core.{AppRole, Repo}
  alias Ecto.Adapters.SQL

  alias Stacks.WritingAssistant.{
    ChatHistory,
    CraftKnowledge,
    CraftRetrieval,
    Embedding,
    Retrieval
  }

  @version 1

  # The five writing-assistant tables this item covers. The first four are
  # per-user (PERSONAL/SENSITIVE); the fifth is platform content.
  @wa_tables ~w(embeddings imported_works corpus_annotations assistant_conversation_turns craft_knowledge)

  # A unit vector on axis `i` of 1024-space: cosine with the same axis is 1.0,
  # with any other axis 0.0 — so "relevance" is exactly controllable and the
  # ONLY reason another user's equally-relevant chunk is absent is the scope.
  defp axis(i), do: for(j <- 0..1023, do: if(j == i, do: 1.0, else: 0.0))

  defp chunk(user_id, axis_index, text, attrs \\ %{}) do
    defaults = %{
      user_id: user_id,
      source_type: "imported_work",
      source_id: Ecto.UUID.generate(),
      embedding: axis(axis_index),
      chunk_text: text,
      chunk_index: 0,
      model: "bge-m3",
      embedding_version: @version
    }

    Repo.insert!(struct(Embedding, Map.merge(defaults, attrs)))
  end

  defp craft(axis_index, title, text) do
    Repo.insert!(%CraftKnowledge{
      source_title: title,
      source_ref: "ref:" <> title,
      chunk_index: 0,
      char_start: 0,
      char_end: String.length(text),
      chunk_text: text,
      embedding: axis(axis_index),
      model: "bge-m3",
      embedding_version: @version
    })
  end

  defp has_priv?(role, table, priv) do
    %{rows: [[granted?]]} =
      SQL.query!(Repo, "SELECT has_table_privilege($1, $2, $3)", [role, table, priv])

    granted?
  end

  describe "the probe drops to the real runtime role (anti-vacuity of everything below)" do
    # ⛔ Without this, a silently-ignored role switch would run every assertion
    # below as a superuser — bypassing the grants and policies they claim to
    # measure. `AppRole.as_app_role` already raises on a failed switch; this
    # states the boundary as an assertion so the file is self-contained.
    test "the suite connects as a superuser; inside the probe it is stacks_app, non-superuser" do
      assert AppRole.superuser?(),
             "the suite's own connection must be a superuser — that is the gap this file works around"

      inside =
        AppRole.as_app_role(fn ->
          %{rows: [[role, super?]]} =
            SQL.query!(
              Repo,
              "SELECT current_user::text, (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)",
              []
            )

          {role, super?}
        end)

      assert inside == {"stacks_app", false},
             "inside the probe the connection must be the non-superuser runtime role, or every " <>
               "isolation and grant check below is measuring a superuser that bypasses them"
    end
  end

  describe "the writing-assistant tables carry NO row-level security — isolation is app-layer" do
    # ⚠️ THE FINDING, asserted as the current fact rather than a failure. The
    # bookshelf family carries FORCED RLS; these do not. The app-layer predicate
    # is therefore the ONLY isolation (proven load-bearing below). If a future
    # change ADDS RLS here — a defence-in-depth improvement — this reds and tells
    # the author to flip it to assert-ON and add a behavioural cross-user pair.
    test "none of the five writing-assistant tables has row-level security enabled" do
      %{rows: rows} =
        SQL.query!(
          Repo,
          """
          SELECT c.relname::text, c.relrowsecurity, c.relforcerowsecurity
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname = 'op' AND c.relname = ANY($1)
          ORDER BY c.relname
          """,
          [@wa_tables]
        )

      assert length(rows) == length(@wa_tables),
             "a writing-assistant table is missing from pg_class: present #{inspect(rows)}, " <>
               "expected all of #{inspect(@wa_tables)}"

      for [name, enabled, forced] <- rows do
        refute enabled, """
        op.#{name} now has row-level security ENABLED. If you just added it, that is a
        defence-in-depth improvement over the app-layer-only posture this file documents —
        update this case to assert RLS is ON and add a behavioural owner-sees-own /
        other-sees-none pair for op.#{name} under the real role (mirror Stacks.RlsEnforcementTest).
        """

        refute forced, "op.#{name} forces RLS but this file still assumes the app-layer posture"
      end
    end
  end

  describe "a reader cannot reach another reader's corpus under the real role (op.embeddings)" do
    test "retrieve/3 as stacks_app returns the reader's own chunks and never another's" do
      me = insert(:user)
      other = insert(:user)
      chunk(me.id, 5, "my private manuscript")
      # Same axis → identically relevant to the query. Only the scope keeps it out.
      chunk(other.id, 5, "their private manuscript")

      texts =
        AppRole.as_app_role(fn ->
          me.id
          |> Retrieval.retrieve(axis(5), embedding_version: @version)
          |> Enum.map(& &1.chunk_text)
        end)

      assert "my private manuscript" in texts

      refute "their private manuscript" in texts,
             "retrieve/3 returned another reader's corpus chunk under the real role"
    end

    # ⛔ THE ANTI-VACUITY PROOF. These tables have NO RLS, so the refute above
    # could pass vacuously — against an empty DB, a role that cannot read the
    # table, or a query that returns nothing for an unrelated reason. This shows
    # the OTHER reader's row is present AND readable by this very role, and that
    # the SAME role reading the SAME table WITHOUT the user predicate reaches it.
    # So the `where user_id` predicate in retrieve/3 is the only thing isolating:
    # drop it and "their private manuscript" leaks. (The sibling
    # Stacks.WritingAssistant.RetrievalTest records the same red under the
    # superuser; this pins it under the real runtime role.)
    test "the user_id predicate is load-bearing — without it the other reader's row is reachable by this role" do
      me = insert(:user)
      other = insert(:user)
      chunk(me.id, 5, "mine")
      chunk(other.id, 5, "theirs")

      {via_app, raw_total, raw_other} =
        AppRole.as_app_role(fn ->
          via_app =
            me.id
            |> Retrieval.retrieve(axis(5), embedding_version: @version)
            |> Enum.map(& &1.chunk_text)

          %{rows: [[total]]} = SQL.query!(Repo, "SELECT count(*) FROM op.embeddings", [])

          %{rows: [[other_n]]} =
            SQL.query!(Repo, "SELECT count(*) FROM op.embeddings WHERE user_id = $1", [
              Ecto.UUID.dump!(other.id)
            ])

          {via_app, total, other_n}
        end)

      assert "mine" in via_app
      refute "theirs" in via_app

      assert raw_total >= 2,
             "stacks_app could see only #{raw_total} rows unfiltered — there is no DB backstop here, " <>
               "so if it cannot see both rows the isolation refute above is vacuous"

      assert raw_other == 1,
             "the other reader's row must be present and readable by stacks_app (it is — no RLS); " <>
               "that it does NOT appear in retrieve/3 is the app-layer predicate working, and dropping " <>
               "that predicate would expose it"
    end
  end

  describe "a reader cannot reach another reader's chat history under the real role (op.assistant_conversation_turns)" do
    test "list_for_post/2 as stacks_app returns only the reader's own turns" do
      me = insert(:user)
      other = insert(:user)
      my_post = insert(:post, user: me)
      their_post = insert(:post, user: other)

      {:ok, _} = ChatHistory.record(me.id, my_post.id, "my question", %{response: "my answer"})

      {:ok, _} =
        ChatHistory.record(other.id, their_post.id, "their question", %{response: "their answer"})

      {mine, cross, raw_total, raw_their_post} =
        AppRole.as_app_role(fn ->
          mine = ChatHistory.list_for_post(me.id, my_post.id) |> Enum.map(& &1.prompt)

          # ⛔ me asking for THEIR post's turns: the predicate is user_id AND
          # post_id, so this must be empty even though the post id is real.
          cross = ChatHistory.list_for_post(me.id, their_post.id) |> Enum.map(& &1.prompt)

          %{rows: [[total]]} =
            SQL.query!(Repo, "SELECT count(*) FROM op.assistant_conversation_turns", [])

          %{rows: [[their_n]]} =
            SQL.query!(
              Repo,
              "SELECT count(*) FROM op.assistant_conversation_turns WHERE post_id = $1",
              [Ecto.UUID.dump!(their_post.id)]
            )

          {mine, cross, total, their_n}
        end)

      assert mine == ["my question"]

      assert cross == [],
             "a reader read another reader's chat turns by naming their post id under the real role"

      # Anti-vacuity: the other reader's turn is present and role-readable; only
      # the user_id predicate hides it from list_for_post/2.
      assert raw_total >= 2
      assert raw_their_post == 1
    end
  end

  describe "the shared craft store is readable by the app role and has no per-user data to isolate (op.craft_knowledge)" do
    test "stacks_app can read op.craft_knowledge — every reader grounds in it" do
      craft(5, "On Writing Well", "cut the clutter so the author's voice can be heard")
      craft(900, "Off Topic", "a principle orthogonal to the query")

      results =
        AppRole.as_app_role(fn ->
          CraftRetrieval.retrieve_by_vector(axis(5), embedding_version: @version)
        end)

      assert [%{source_title: "On Writing Well"} | _] = results,
             "stacks_app could not read op.craft_knowledge, or the read came back empty"
    end

    test "op.craft_knowledge carries no user-referencing column — there is nothing per-user to isolate" do
      %{rows: rows} =
        SQL.query!(
          Repo,
          "SELECT column_name FROM information_schema.columns WHERE table_schema = 'op' AND table_name = 'craft_knowledge'",
          []
        )

      names = List.flatten(rows)

      refute Enum.any?(names, &String.contains?(&1, "user")),
             "op.craft_knowledge gained a user-referencing column (#{inspect(names)}). It is platform " <>
               "content and must stay user-free, or erasure and export would both have to reach it."
    end
  end

  describe "grants under the real runtime role" do
    test "stacks_app holds full CRUD on every writing-assistant table" do
      for table <- @wa_tables, priv <- ~w(SELECT INSERT UPDATE DELETE) do
        assert has_priv?("stacks_app", "op.#{table}", priv),
               "stacks_app is missing #{priv} on op.#{table}, so the assistant cannot operate as the " <>
                 "least-privilege runtime role"
      end
    end

    test "stacks_app can write and read its OWN corpus row under the real role" do
      user = insert(:user)

      count =
        AppRole.as_app_role(fn ->
          Repo.insert!(
            struct(Embedding, %{
              user_id: user.id,
              source_type: "shelf",
              source_id: Ecto.UUID.generate(),
              embedding: axis(1),
              chunk_text: "the reader's own writing",
              chunk_index: 0,
              model: "bge-m3",
              embedding_version: @version
            })
          )

          %{rows: [[n]]} =
            SQL.query!(Repo, "SELECT count(*) FROM op.embeddings WHERE user_id = $1", [
              Ecto.UUID.dump!(user.id)
            ])

          n
        end)

      assert count == 1,
             "stacks_app could not INSERT+SELECT its own corpus row under the real role"
    end

    # ⛔ The warehouse roles must NOT reach the per-user corpus nor the
    # confidential craft store. `op.embeddings` kept a SELECT grant to
    # stacks_dbt/stacks_readonly because it predated the default-privilege revoke;
    # the accompanying migration removes it. Before that migration this case reds
    # on op.embeddings — proven: role_table_grants showed
    # `stacks_dbt|embeddings|SELECT` and `stacks_readonly|embeddings|SELECT`.
    test "the corpus and craft store are NOT exposed to the warehouse roles (stacks_dbt / stacks_readonly)" do
      for table <- @wa_tables, role <- ~w(stacks_dbt stacks_readonly) do
        refute has_priv?(role, "op.#{table}", "SELECT"),
               "#{role} can SELECT op.#{table}. The writing-assistant tables are per-user/confidential " <>
                 "and are deliberately not a warehouse source — a new op table is unreadable by the " <>
                 "warehouse roles until granted deliberately, which is where a reviewer catches a " <>
                 "personal table heading for the warehouse."
      end
    end

    # ⚠️ The brief's example "no raw audit read" is OUTDATED: the GDPR audit
    # surface and the one-door scrub give stacks_app SELECT + INSERT on the audit
    # log deliberately. The real least-privilege boundary is that it can APPEND
    # and READ but can NOT mutate the log — immutability enforced at the grant,
    # not only the append-only trigger.
    test "stacks_app may append to and read the audit log but may NOT mutate it" do
      assert has_priv?("stacks_app", "audit.audit_log", "SELECT")
      assert has_priv?("stacks_app", "audit.audit_log", "INSERT")
      refute has_priv?("stacks_app", "audit.audit_log", "UPDATE")
      refute has_priv?("stacks_app", "audit.audit_log", "DELETE")

      # ⚠️ A DELETE, not an UPDATE: a DELETE references no column, so Postgres
      # cannot fail it at column-analysis before the privilege check — the
      # table-level DELETE privilege (which stacks_app lacks) is what must bite,
      # and `WHERE false` keeps it inert even if the grant check were somehow
      # skipped. The error is the GRANT (42501 permission denied), reached before
      # the append-only trigger would fire.
      error =
        assert_raise Postgrex.Error, fn ->
          AppRole.as_app_role(fn ->
            SQL.query!(Repo, "DELETE FROM audit.audit_log WHERE false", [])
          end)
        end

      assert error.postgres.message =~ "permission denied",
             "a DELETE on audit.audit_log as stacks_app was refused for a reason other than the " <>
               "missing grant (got: #{error.postgres.message}) — the grant boundary is what must bite"
    end
  end
end
