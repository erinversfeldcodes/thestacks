defmodule Stacks.GDPR.Deletion do
  @moduledoc """
      GDPR right-to-erasure: deletes all of a user's operational data in one
      `Ecto.Multi` transaction, then writes an audit record. `op.event_log`
      rows are preserved (immutable stream) but the user's own rows have
      `payload`/`metadata` scrubbed to `{}` in place — current emitters are
      UUID-only, so this is a safety net for pre-121 legacy rows. Uploaded
      images are erased both ways: R2 objects deleted, DB rows cascade.
      A schema-guard test walks every table naming `user_id` and fails when a
      new one is not covered here — free-text must be deleted/anonymised,
      never just author-nulled.

      `audit.audit_log` is treated the same way as `op.event_log`, and for the
      same reason: the trail is retained so the platform can still answer "who
      did what, when", but it keeps no detail about a person who asked to be
      forgotten. The user's own rows keep `user_id`, `action`, `resource_type`,
      `occurred_at` and the request shape, and give up the two fields that carry
      the person: `metadata` (free text an operator typed, plus shelving detail)
      and `ip_address`. The IP matters as much as the text — it is an unkeyed
      digest, so it is a recoverable network identifier rather than an anonymous
      one, and retaining it would leave the erased reader locatable through a
      column that merely looks hashed.

      The `user.data_deleted` row written at the end is deliberately NOT scrubbed:
      it is the operator's own accountability record, is written after the scrub,
      and carries `user_id: nil`, so it falls outside the scrubbed scope by
      construction rather than by an exception.

      ⛔ The scrub authorisation is ONE STATEMENT. `app.audit_gdpr_erasure` is
      armed once at the top of the transaction and a statement-level trigger
      disarms it the moment any UPDATE on the table completes. So the scrub must
      stay a single `update_all` covering every one of the user's rows; splitting
      it into two passes would leave the second one blocked by the append-only
      trigger and fail the erasure.

      Outstanding GDPR export objects are erased too. They live only in object
      storage, so no table names them and the schema guard cannot see them;
      `Stacks.GDPR.ExportDelivery` finds them by key prefix instead.
  """

  # Ecto.Multi uses an opaque MapSet internally; dialyzer cannot resolve the
  # opaque subterms after Multi.new() and fires call_without_opaque on every
  # chained call. This is a known false positive.
  @dialyzer :no_opaque

  import Ecto.Query

  require Logger

  alias Core.Repo
  alias Ecto.Multi
  alias Stacks.Accounts.AuthTokenFamily
  alias Stacks.Accounts.User
  alias Stacks.Audit
  alias Stacks.Blog.PostComment
  alias Stacks.Books.UploadedImage
  alias Stacks.Events.EventLog
  alias Stacks.Feedback.Entry, as: FeedbackEntry
  alias Stacks.Feeds.FeedCacheEntry
  alias Stacks.GDPR.ExportDelivery
  alias Stacks.GDPR.ImageRetention
  alias Stacks.Imports.LibraryImport
  alias Stacks.Scope
  alias Stacks.Shelving.{Bookshelf, Placement, PlacementHistory}
  alias Stacks.Storage
  alias Stacks.WritingAssistant.LoraAdapter

  @doc """
      Previews what `delete_user_data/2` would erase for a user WITHOUT mutating
      anything — the read-only counterpart used by the operator dry-run
      (`Stacks.Release.gdpr_erase_user/1`).

      Returns `{:ok, counts}` with a per-target row count, or
      `{:error,:user_not_found}` if no user has that id.

      ⚠️ The claim that this uses "the exact same scopes the erasure uses" was
      false when written: the erasure leads with `Scope.multi_step/2` and this
      read nothing at all. The operator dry-run runs through `rpc` on a live
      node — as the least-privilege role — so the two secured reads below were
      refused, and a dry-run that cannot read is worse than none: it precedes an
      irreversible action and the operator reads its output as the plan. Now
      genuinely scoped to the same user, so the preview and the erasure see one
      row set.
  """
  @spec preview_user_data(binary()) :: {:ok, map()} | {:error, :user_not_found}
  def preview_user_data(user_id) do
    case Repo.get(User, user_id) do
      nil -> {:error, :user_not_found}
      _user -> Scope.with_user(user_id, fn -> do_preview_user_data(user_id) end)
    end
  end

  defp do_preview_user_data(user_id) do
    bookshelf_ids =
      Repo.all(from bs in Bookshelf, where: bs.user_id == ^user_id, select: bs.id)

    {:ok,
     %{
       bookshelves: length(bookshelf_ids),
       placements: count(from p in Placement, where: p.bookshelf_id in ^bookshelf_ids),
       placement_history:
         count(
           from h in PlacementHistory,
             where: h.from_bookshelf in ^bookshelf_ids or h.to_bookshelf in ^bookshelf_ids
         ),
       feed_cache: count(from fc in FeedCacheEntry, where: fc.bookshelf_id in ^bookshelf_ids),
       uploaded_images: count(from i in UploadedImage, where: i.user_id == ^user_id),
       lora_adapters: count(from a in LoraAdapter, where: a.user_id == ^user_id),
       library_imports: count(from li in LibraryImport, where: li.user_id == ^user_id),
       feedback_entries: count(from f in FeedbackEntry, where: f.user_id == ^user_id),
       comments_anonymised: count(from c in PostComment, where: c.author_id == ^user_id),
       event_log_rows_scrubbed: count(user_event_log_query(user_id)),
       audit_log_rows_scrubbed: count(user_audit_log_query(user_id)),
       sessions_revoked: session_row_count(Repo, user_id)
     }}
  end

  defp count(query), do: Repo.aggregate(query, :count)

  defp session_row_count(repo, user_id) do
    families = repo.aggregate(from(f in AuthTokenFamily, where: f.user_id == ^user_id), :count)

    tokens =
      repo.aggregate(
        from(t in "guardian_tokens", prefix: "op", where: t.sub == ^to_string(user_id)),
        :count,
        :jti
      )

    families + tokens
  end

  # The erased user's own audit rows. `user_id` is the whole scope on purpose:
  # the `user.data_deleted` row is written with a nil user_id, so the record of
  # the erasure is outside this query by construction and cannot be scrubbed by
  # the pass that the erasure itself performs.
  defp user_audit_log_query(user_id) do
    from(a in "audit_log", prefix: "audit", where: a.user_id == type(^user_id, :binary_id))
  end

  defp user_event_log_query(user_id) do
    uid = to_string(user_id)

    from(e in EventLog,
      where:
        (e.aggregate_type == "user" and e.aggregate_id == ^user_id) or
          fragment("? ->> 'user_id' = ?", e.payload, ^uid) or
          fragment("? ->> 'author_id' = ?", e.payload, ^uid) or
          fragment("? ->> 'seller_id' = ?", e.payload, ^uid)
    )
  end

  @doc """
      Deletes all operational data for a user.

      `opts` may carry `:reason` (operator justification — recorded, encrypted, in
      the `user.data_deleted` audit row's metadata; do NOT put the data subject's
      personal data in it) and `:actor` (who initiated the erasure).

      Returns `{:ok, map}` on success.
  """
  @spec delete_user_data(binary(), keyword()) :: {:ok, map()} | {:error, atom(), term(), map()}
  def delete_user_data(user_id, opts \\ []) do
    audit_metadata = opts |> Keyword.take([:reason, :actor]) |> Map.new()

    Multi.new()
    # ⚠️ FIRST, before any step touches a row-level-secured table. Erasure
    # reads and deletes this user's bookshelves and placements, and those
    # policies refuse a query with no scope — so a Multi that set the erasure
    # GUC first and the RLS scope later would fail on its second step.
    |> Scope.multi_step(user_id)
    |> Multi.run(:set_gdpr_guc, fn repo, _ ->
      repo.query!("SET LOCAL app.audit_gdpr_erasure = 'true'")
      {:ok, :set}
    end)
    |> Multi.run(:bookshelves, fn repo, _ ->
      bookshelves = repo.all(from bs in Bookshelf, where: bs.user_id == ^user_id)
      {:ok, bookshelves}
    end)
    |> Multi.run(:bookshelf_ids, fn _repo, %{bookshelves: bookshelves} ->
      {:ok, Enum.map(bookshelves, & &1.id)}
    end)
    |> Multi.run(:delete_library_imports, fn repo, _ ->
      {count, _} = repo.delete_all(from li in LibraryImport, where: li.user_id == ^user_id)
      {:ok, count}
    end)
    |> Multi.run(:delete_history, fn repo, %{bookshelf_ids: bookshelf_ids} ->
      {count, _} =
        repo.delete_all(
          from h in PlacementHistory,
            where: h.from_bookshelf in ^bookshelf_ids or h.to_bookshelf in ^bookshelf_ids
        )

      {:ok, count}
    end)
    |> Multi.run(:delete_placements, fn repo, %{bookshelf_ids: bookshelf_ids} ->
      {count, _} = repo.delete_all(from p in Placement, where: p.bookshelf_id in ^bookshelf_ids)
      {:ok, count}
    end)
    |> Multi.run(:delete_feed_cache, fn repo, %{bookshelf_ids: bookshelf_ids} ->
      {count, _} =
        repo.delete_all(from fc in FeedCacheEntry, where: fc.bookshelf_id in ^bookshelf_ids)

      {:ok, count}
    end)
    |> Multi.run(:delete_bookshelves, fn repo, _ ->
      {count, _} = repo.delete_all(from bs in Bookshelf, where: bs.user_id == ^user_id)
      {:ok, count}
    end)
    # DELETE, not author-null: the body is the reader's own words, and a row
    # that survives with a null user_id is a message from someone who asked to
    # be forgotten sitting in the owner's queue. Explicit rather than left to
    # the FK cascade so the operator summary can report a count.
    |> Multi.run(:delete_feedback_entries, fn repo, _ ->
      {count, _} = repo.delete_all(from f in FeedbackEntry, where: f.user_id == ^user_id)
      {:ok, count}
    end)
    |> Multi.run(:erase_comments, fn repo, _ ->
      {count, _} =
        repo.update_all(
          from(c in PostComment, where: c.author_id == ^user_id),
          set: [body: "[deleted]", author_id: nil]
        )

      {:ok, count}
    end)
    |> Multi.run(:uploaded_image_rows, fn repo, _ ->
      rows =
        repo.all(
          from i in UploadedImage,
            where: i.user_id == ^user_id,
            select: %{id: i.id, storage_path: i.storage_path}
        )

      {:ok, rows}
    end)
    # ⛔ THE COUNT IS WHAT WENT, NOT WHAT WAS ATTEMPTED. This step used to call
    # `delete_storage_objects/1` for its side effect and report `length(rows)` —
    # so during a storage outage an erasure reported five objects deleted having
    # deleted none, and then removed the rows, leaving objects no row points at.
    #
    # ⚖️ The policy is unchanged and deliberate: a failure here must NOT abort
    # the erasure. A surviving row still pointing a reader at their image is the
    # leak this step exists to prevent, and it is worse than a leaked object.
    # What changes is that the failure is now VISIBLE, and the keys are written
    # down at the only moment anything still knows them — after the rows go,
    # nothing links those objects to this user, or to any user, ever again.
    |> Multi.run(:delete_image_objects, fn _repo, %{uploaded_image_rows: rows} ->
      {deleted, absent, failed} = ImageRetention.delete_storage_objects(rows)

      if failed != [] do
        Logger.error(
          "Deletion: #{length(failed)} image object(s) survived erasure for #{user_id} and are " <>
            "now unattributable — keys: #{inspect(Enum.map(failed, & &1.storage_path))}"
        )
      end

      # Count both removed-now and already-gone as handled: either way the bytes
      # are no longer present. Only `failed` left an object behind, logged above.
      {:ok, length(deleted) + length(absent)}
    end)
    |> Multi.run(:delete_uploaded_images, fn repo, %{uploaded_image_rows: rows} ->
      ids = Enum.map(rows, & &1.id)
      {count, _} = repo.delete_all(from i in UploadedImage, where: i.id in ^ids)
      {:ok, count}
    end)
    |> Multi.run(:delete_export_objects, fn _repo, _ ->
      case ExportDelivery.delete_user_exports(user_id) do
        {:ok, count} ->
          {:ok, count}

        {:error, reason} ->
          # Storage being down must not strand the user's rows in the database.
          # The deadline in each export key means the sweep still collects them.
          Logger.error(
            "Deletion: export objects for #{user_id} survived erasure: #{inspect(reason)}"
          )

          {:ok, 0}
      end
    end)
    # ⛔ THE ADAPTER IS A COPY OF THE CORPUS, so it goes the way the corpus does.
    # A LoRA adapter is trained on the author's own writing and memorises it (a
    # canary repeated 16× reproduces in full on a 7B LoRA), so it is erased at
    # the corpus's classification. The ROW is removed by the user-FK CASCADE on
    # `repo.delete(user)` below; this pair of steps removes the WEIGHTS from
    # object storage, which the cascade cannot reach — the artifact lives in
    # another system and the row is the only thing that knows its key.
    #
    # ⚠️ Both steps MUST run BEFORE `:delete_user`: after the cascade fires the
    # storage_ref is gone and nothing links the object to this user, or to any
    # user. Same ordering and best-effort policy as the uploaded-image and
    # export-object steps above (`delete_adapter_artifacts/2`).
    |> Multi.run(:lora_adapter_refs, fn repo, _ ->
      {:ok, adapter_storage_refs(repo, user_id)}
    end)
    |> Multi.run(:delete_lora_adapter_objects, fn _repo, %{lora_adapter_refs: refs} ->
      {:ok, delete_adapter_artifacts(refs, user_id)}
    end)
    |> Multi.run(:sessions_to_revoke, fn repo, _ ->
      {:ok, session_row_count(repo, user_id)}
    end)
    |> Multi.run(:settle_invites_naming_user, fn repo, _ ->
      settle_invites(repo, user_id, Keyword.get(opts, :restore_invite, false))
    end)
    |> Multi.run(:delete_user, fn repo, _ ->
      case repo.get(User, user_id) do
        nil -> {:error, :user_not_found}
        user -> repo.delete(user)
      end
    end)
    |> Multi.run(:scrub_event_log, fn repo, _ ->
      {count, _} =
        repo.update_all(user_event_log_query(user_id), set: [payload: %{}, metadata: %{}])

      {:ok, count}
    end)
    |> Multi.run(:scrub_audit_log, fn repo, _ ->
      # NULL rather than an encrypted empty map: `metadata` is ciphertext in a
      # bytea column, and the reader already maps a null to `%{}`, so this lands
      # on the same value a scrubbed event_log row reads back as — without
      # writing a fresh ciphertext whose key would then outlive the erasure.
      #
      # ⛔ Through a SECURITY DEFINER function rather than `update_all`, because
      # the runtime role deliberately does NOT hold UPDATE on `audit.audit_log`
      # — the audit trail stays append-only at the role level, so no bug in
      # application code can reach an audit row's columns at all. The function
      # is narrower than the grant it replaces: two columns, selected by one
      # user id, with no way to delete a row or touch `action`,
      # `resource_type`, `resource_id` or `occurred_at`.
      #
      # ⚠️ Measured before it existed: the role held INSERT only, this step
      # raised `42501 permission denied for table audit_log`, and because it
      # runs AFTER `repo.delete(user)` the abort rolled the user deletion back
      # too — so erasure was discarded on its only attempt while the caller had
      # already been handed a 202.
      #
      # The `app.audit_gdpr_erasure` authorisation armed earlier in this Multi
      # still governs the mutation: the function does not arm it, the
      # append-only trigger still checks it, and the statement-level trigger
      # still disarms it afterwards, so one authorisation still covers exactly
      # one statement.
      %{rows: [[count]]} =
        repo.query!("SELECT audit.scrub_for_erasure($1)", [Ecto.UUID.dump!(user_id)])

      {:ok, count}
    end)
    |> Multi.run(:revoke_sessions, fn repo, %{sessions_to_revoke: expected} ->
      case session_row_count(repo, user_id) do
        0 -> {:ok, expected}
        survivors -> {:error, {:sessions_survived_erasure, survivors}}
      end
    end)
    |> Multi.run(:audit, fn _repo, _ ->
      Audit.log(nil, "user.data_deleted",
        resource_type: "user",
        resource_id: user_id,
        metadata: audit_metadata
      )
    end)
    |> Multi.run(:reset_gdpr_guc, fn repo, _ ->
      repo.query!("RESET app.audit_gdpr_erasure")
      {:ok, :reset}
    end)
    |> Repo.transaction()
  end

  # The storage keys of the user's trained LoRA adapters. A null ref is an
  # adapter whose weights were never persisted — nothing to delete.
  defp adapter_storage_refs(repo, user_id) do
    repo.all(
      from a in LoraAdapter,
        where: a.user_id == ^user_id and not is_nil(a.storage_ref),
        select: a.storage_ref
    )
  end

  # Removes each trained-adapter artifact from object storage, best-effort, and
  # returns the count actually removed. A storage failure must NOT abort the
  # erasure — the row still goes via the user-FK cascade — but the surviving key
  # is logged while something still links it to this user; once the row is gone
  # nothing attributes the object to anyone.
  defp delete_adapter_artifacts(refs, user_id) do
    {deleted, failed} =
      Enum.reduce(refs, {0, []}, fn ref, {ok, bad} ->
        case Storage.delete_object(ref) do
          :ok -> {ok + 1, bad}
          {:error, _reason} -> {ok, [ref | bad]}
        end
      end)

    if failed != [] do
      Logger.error(
        "Deletion: #{length(failed)} LoRA adapter artifact(s) survived erasure for " <>
          "#{user_id} and are now unattributable — refs: #{inspect(failed)}"
      )
    end

    deleted
  end

  defp settle_invites(repo, user_id, restore?) do
    user_email =
      case repo.get(User, user_id) do
        nil -> nil
        user -> user.email
      end

    if restore? do
      repo.update_all(
        from(i in Stacks.Accounts.InviteCode,
          where: i.redeemed_by_id == ^user_id and i.use_count > 0
        ),
        inc: [use_count: -1],
        set: [redeemed_at: nil]
      )
    end

    {:ok, %{scrubbed: scrub_invites(repo, user_id, user_email), restored: restore?}}
  end

  # Three ways a user can be named by an invitation, and all three must scrub —
  # but NOT all three the same way, which is the subtlety that cost a round here.
  #
  # ⚠️ `issued_by_id` was missing, and its absence was invisible: `op.invites`'
  # user FK is `:nilify_all`, so erasing an ISSUER nulled the reference and left
  # `note` — the issuer's own free text about a named person, e.g. "Mara from the
  # book club" — plus `invited_email`, a third party's address, sitting in the
  # row forever. Author-nulled, content retained. That is exactly the
  # `op.post_comments.body` defect this project has already shipped once, and the
  # erasure schema-guard could not catch it because the guard asserts FK
  # behaviour, not that free text actually went.
  #
  # ⚠️ And then adding the issuer to a SINGLE `update_all` was wrong in the other
  # direction: it widened WHICH ROWS matched without narrowing WHAT WAS SET, so a
  # redeemer-shaped `set` landed on rows that matched for an issuer-shaped reason
  # and nulled a THIRD PARTY's `redeemed_by_id`. Consequences, all real:
  #
  #   * `GDPR.Export` finds a person's invitation by `redeemed_by_id`, so the
  #     redeemer's own data export silently lost the invitation that admitted
  #     them — a right-of-access regression triggered by someone else's erasure.
  #   * `Invites.consume_invite/2` reads `is_nil(redeemed_by_id)` as "not yet
  #     redeemed", so on a multi-use code the next redeemer overwrote it.
  #   * The row was left incoherent: a `redeemed_at` and a `use_count` with no
  #     redeemer.
  #
  # Hence two statements. The rule is that a row's `set` must answer the same
  # question its `where` asked.
  defp scrub_invites(repo, user_id, user_email) do
    # ⚠️ THE ORDER OF THESE TWO BLOCKS IS LOAD-BEARING, and the sum at the end
    # is what makes it so.
    #
    # One row can satisfy both predicates — you redeemed your own invitation —
    # and the results are summed. It counts once rather than twice only because
    # the SUBJECT update runs first and nulls `note` and `invited_email`, so the
    # author update's `not is_nil(note) or not is_nil(invited_email)` no longer
    # matches that row. Swap them and the author update runs while
    # `redeemed_by_id` is still set, the subject update then matches, and one row
    # reports as two.
    #
    # Measured, and pinned by a test that swaps them to confirm it fails. If
    # either WHERE widens, re-check the sum rather than trusting this note.
    #
    # Named as the REDEEMER, or by the address the invitation was written to:
    # the redemption link is this person's own, so it goes with them.
    {as_subject, _} =
      repo.update_all(
        from(i in Stacks.Accounts.InviteCode,
          where:
            i.redeemed_by_id == ^user_id or
              (not is_nil(i.invited_email) and
                 fragment("lower(?)", i.invited_email) == ^String.downcase(user_email || "")),
          where: not is_nil(i.note) or not is_nil(i.invited_email) or not is_nil(i.redeemed_by_id)
        ),
        set: [note: nil, invited_email: nil, redeemed_by_id: nil]
      )

    # Named as the ISSUER: their free text and the address they typed are theirs
    # to lose. Who redeemed is somebody else's record and stays. `issued_by_id`
    # itself is nulled by the FK, so it is deliberately absent from the `set`.
    {as_author, _} =
      repo.update_all(
        from(i in Stacks.Accounts.InviteCode,
          where: i.issued_by_id == ^user_id,
          where: not is_nil(i.note) or not is_nil(i.invited_email)
        ),
        set: [note: nil, invited_email: nil]
      )

    as_subject + as_author
  end
end
