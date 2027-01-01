defmodule Stacks.Blog do
  @moduledoc """
      Context for blog features: posts and their book associations.

      All writes enforce a visibility ceiling — a post's visibility cannot be
      less restrictive than the author's `profile_visibility`.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Core.Repo
  alias Stacks.AI.CallLog
  alias Stacks.Blog.{Post, PostBookAssociation, PostComment}
  alias Stacks.Events
  alias Stacks.Visibility

  @doc """
      Creates a blog post for the given user.

      The post defaults to `visibility: "owner"` (draft mode). If the caller
      supplies a visibility that is less restrictive than the user's
      `profile_visibility`, creation fails with `{:error,:visibility_ceiling}`.
  """
  @spec create_post(Stacks.Accounts.User.t(), map()) ::
          {:ok, Post.t()} | {:error, Ecto.Changeset.t() | atom()}
  def create_post(user, attrs) do
    attrs =
      attrs
      |> Map.put(:user_id, user.id)
      |> Map.put_new(:syndicated, user.syndication_default)

    requested_visibility = Map.get(attrs, :visibility, "owner")

    with :ok <- validate_ceiling(requested_visibility, user.profile_visibility) do
      %Post{}
      |> post_changeset(attrs)
      |> Repo.insert()
      |> tap_ok(fn post ->
        Events.emit_safe(%{
          event_type: "blog.post_created",
          aggregate_type: "post",
          aggregate_id: post.id,
          schema_version: 2,
          payload: %{user_id: user.id, visibility: post.visibility}
        })
      end)
    end
  end

  @doc """
      Updates a blog post. Only the post owner may update.

      Returns `{:error,:not_found}` if the post does not exist,
      `{:error,:unauthorized}` if the caller is not the owner, or
      `{:error,:visibility_ceiling}` if the new visibility exceeds the ceiling.
  """
  @spec update_post(Post.t(), Stacks.Accounts.User.t(), map()) ::
          {:ok, Post.t()} | {:error, Ecto.Changeset.t() | atom()}
  def update_post(%Post{} = post, user, attrs) do
    requested_visibility = Map.get(attrs, :visibility, post.visibility)

    with :ok <- check_ownership(post, user),
         :ok <- validate_ceiling(requested_visibility, user.profile_visibility) do
      post
      |> post_changeset(attrs)
      |> Repo.update()
      |> tap_ok(fn updated_post ->
        Events.emit_safe(%{
          event_type: "blog.post_updated",
          aggregate_type: "post",
          aggregate_id: updated_post.id,
          schema_version: 2,
          payload: %{
            user_id: user.id,
            visibility: updated_post.visibility
          }
        })
      end)
    end
  end

  @doc """
      Publishes a draft post by setting `published_at` to now.

      Only the post owner may publish. Emits `blog.post_published`.
  """
  @spec publish_post(Post.t(), Stacks.Accounts.User.t()) ::
          {:ok, Post.t()} | {:error, Ecto.Changeset.t() | atom()}
  def publish_post(%Post{} = post, user) do
    with :ok <- check_ownership(post, user) do
      post
      |> post_changeset(%{published_at: DateTime.utc_now()})
      |> validate_required([:title, :body], message: "is needed before publishing")
      |> Repo.update()
      |> tap_ok(fn published_post ->
        Events.emit_safe(%{
          event_type: "blog.post_published",
          aggregate_type: "post",
          aggregate_id: published_post.id,
          schema_version: 2,
          payload: %{user_id: user.id}
        })
      end)
    end
  end

  @doc """
      Unpublishes a post by clearing `published_at`.

      Only the post owner may unpublish.
  """
  @spec unpublish_post(Post.t(), Stacks.Accounts.User.t()) ::
          {:ok, Post.t()} | {:error, atom()}
  def unpublish_post(%Post{} = post, user) do
    with :ok <- check_ownership(post, user) do
      post
      |> post_changeset(%{published_at: nil})
      |> Repo.update()
    end
  end

  @doc """
      Deletes a blog post. Only the post owner may delete.
  """
  @spec delete_post(Post.t(), Stacks.Accounts.User.t()) ::
          {:ok, Post.t()} | {:error, atom()}
  def delete_post(%Post{} = post, user) do
    with :ok <- check_ownership(post, user) do
      Repo.delete(post)
      |> tap_ok(fn deleted_post ->
        Events.emit_safe(%{
          event_type: "blog.post_deleted",
          aggregate_type: "post",
          aggregate_id: deleted_post.id,
          payload: %{user_id: user.id}
        })
      end)
    end
  end

  @doc """
      Fetches a single post by ID.

      Returns `nil` if the post does not exist.
  """
  @spec get_post(String.t()) :: Post.t() | nil
  def get_post(id), do: Repo.get(Post, id)

  @doc """
      Fetches a single post by ID, applying visibility filtering for the viewer.

      Returns `nil` if the post does not exist or is not visible to the viewer.
      The viewer is either `:unauthenticated` or `{:platform_user, user_id}`.
  """
  @spec get_post_for_viewer(String.t(), term()) :: Post.t() | nil
  def get_post_for_viewer(id, viewer) do
    case Repo.get(Post, id) do
      nil ->
        nil

      post ->
        post = Repo.preload(post, :user)
        if Visibility.can_view?(post, viewer), do: post, else: nil
    end
  end

  @doc """
      Lists all posts by a given user, filtered by viewer visibility.

      Returns only published posts that the viewer is allowed to see.
      The owner always sees all their own posts (including drafts).
  """
  @spec list_user_posts(String.t(), term()) :: [Post.t()]
  def list_user_posts(user_id, viewer) do
    query =
      case viewer do
        {:platform_user, ^user_id} ->
          from(p in Post,
            where: p.user_id == ^user_id,
            order_by: [desc: p.created_at]
          )

        _ ->
          from(p in Post,
            where: p.user_id == ^user_id and not is_nil(p.published_at),
            order_by: [desc: p.published_at]
          )
      end

    query
    |> Repo.all()
    |> Repo.preload(:user)
    |> Visibility.filter_visible(viewer)
  end

  @doc """
      Lists published posts across ALL authors that `viewer` may read, newest first.

      This is the discovery feed — "what is there to read here" — as distinct from
      `list_user_posts/2`, which answers "what has this author written". A reader
      who has not signed in gets the `public` posts; signing in additionally
      surfaces the `platform` ones, because that is what those two levels mean.

      Two deliberate exclusions. Drafts (`owner`) never appear, for anyone,
      including their own author: a discovery surface is not a drafts folder, and
      the author's own archive already shows them. `group` posts are addressed to a
      particular group rather than offered to be found, so they stay out even for a
      member who could open one directly.

      `Visibility.can_view?/2` remains the authority on the rest — the profile
      ceiling, blocks and the age gate all resolve there. The query narrows what is
      read from the database; it does not decide anything the visibility rules
      would otherwise decide, so a change to those rules reaches this feed too.

      The window is bounded (`:limit`, default 50) and applied BEFORE the visibility
      filter, so a reader can receive fewer than `limit` posts. That is honest for a
      feed — the alternative, over-fetching until the page is full, makes the cost
      of a request depend on how much of the corpus the reader is excluded from.

      ⛔ What makes that honest rather than broken is the cursor, and for a long
      time there wasn't one. A short page is fine; a short page you cannot page
      past is a corpus with an unreachable tail. The feed read the newest 50 rows
      and stopped there forever, so a reader blocked by the authors of those 50
      saw an EMPTY feed with older posts they were welcome to read sitting behind
      it, and no request could reach them.

      ⚠️ `next_cursor` is therefore taken from the last row SCANNED, not the last
      row returned. That distinction is the whole fix: a cursor derived from the
      last VISIBLE post cannot advance past a window the reader sees none of — the
      next request re-reads the same hidden rows and comes back empty again, which
      is the same dead end one page further in.

      The cursor is a keyset on `(published_at, id)`, not an offset: a post
      published between two requests shifts every offset by one and makes a reader
      see a duplicate or miss a post, whereas a keyset is stable under insertion.
      `id` is there only as a tie-break, because `published_at` collides when posts
      are published in the same transaction and a keyset needs a total order.

      It is opaque on purpose (base64url) — clients echo it back, they do not build
      one — and an unparseable cursor is `{:error, :invalid_cursor}` rather than a
      silent restart from the top, which an infinite scroll would turn into a loop.
  """
  @feed_limit 50
  @feed_max_limit 100

  @spec page_public_posts(term(), keyword()) ::
          {:ok, %{posts: [Post.t()], next_cursor: String.t() | nil}}
          | {:error, :invalid_cursor}
  def page_public_posts(viewer, opts \\ []) do
    limit =
      opts
      |> Keyword.get(:limit, @feed_limit)
      |> max(1)
      |> min(@feed_max_limit)

    with {:ok, cursor} <- decode_cursor(Keyword.get(opts, :after)) do
      scanned =
        feed_query()
        |> seek_past(cursor)
        |> limit(^limit)
        |> Repo.all()
        |> Repo.preload(:user)

      {:ok,
       %{
         posts: Visibility.filter_visible(scanned, viewer),
         next_cursor: next_cursor(scanned, limit)
       }}
    end
  end

  defp feed_query do
    from(p in Post,
      where: not is_nil(p.published_at) and p.visibility in ["public", "platform"],
      order_by: [desc: p.published_at, desc: p.id]
    )
  end

  defp seek_past(query, nil), do: query

  defp seek_past(query, {at, id}) do
    # A row-value comparison, so the two columns are one keyset rather than two
    # independent predicates — `published_at <= ? AND id < ?` would drop every
    # older post whose id happens to sort high.
    from(p in query,
      where:
        fragment(
          "(?, ?) < (?, ?)",
          p.published_at,
          p.id,
          type(^at, :utc_datetime_usec),
          type(^id, Ecto.UUID)
        )
    )
  end

  # A full window means there may be more; a short one means the scan reached the
  # end of the corpus, and a cursor then would invite one more empty request.
  defp next_cursor(scanned, limit) when length(scanned) < limit, do: nil

  defp next_cursor(scanned, _limit) do
    last = List.last(scanned)
    raw = "#{DateTime.to_unix(last.published_at, :microsecond)}:#{last.id}"
    Base.url_encode64(raw, padding: false)
  end

  defp decode_cursor(blank) when blank in [nil, ""], do: {:ok, nil}

  defp decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         [unix, id] <- String.split(raw, ":", parts: 2),
         {micro, ""} <- Integer.parse(unix),
         {:ok, at} <- DateTime.from_unix(micro, :microsecond),
         {:ok, id} <- Ecto.UUID.cast(id) do
      {:ok, {at, id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_), do: {:error, :invalid_cursor}

  @doc """
      Re-evaluates all of a user's published posts against a new profile visibility ceiling.

      Any post whose visibility is less restrictive than the new ceiling is tightened
      to match the ceiling. Returns the count of posts that were tightened.
  """
  @spec tighten_posts_to_ceiling(String.t(), String.t()) :: {:ok, non_neg_integer()}
  def tighten_posts_to_ceiling(user_id, new_profile_visibility) do
    posts_to_tighten =
      from(p in Post,
        where: p.user_id == ^user_id
      )
      |> Repo.all()
      |> Enum.filter(fn post ->
        Visibility.validate_visibility_ceiling(post.visibility, new_profile_visibility, :post) !=
          :ok
      end)

    Repo.transaction(fn ->
      Enum.each(posts_to_tighten, fn post ->
        post
        |> post_changeset(%{visibility: new_profile_visibility})
        |> Repo.update!()
      end)
    end)

    {:ok, length(posts_to_tighten)}
  end

  @doc """
      Manually associates a book with a post.
  """
  @spec associate_book(Post.t(), String.t(), map()) ::
          {:ok, PostBookAssociation.t()} | {:error, Ecto.Changeset.t()}
  def associate_book(%Post{} = post, book_id, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          post_id: post.id,
          book_id: book_id,
          source: "manual",
          confidence: 1.0,
          visible: true
        },
        attrs
      )

    %PostBookAssociation{}
    |> post_book_association_changeset(attrs)
    |> Repo.insert()
  end

  @doc """
      Lists book associations for a post.
  """
  @spec list_associations(String.t()) :: [PostBookAssociation.t()]
  def list_associations(post_id) do
    from(a in PostBookAssociation,
      where: a.post_id == ^post_id,
      # ⛔ SECONDARY KEYS, or what the reader sees on a tie is undetermined.
      # This ordered by `confidence` alone, so two rows at equal confidence
      # came back in whatever order the plan produced — and the dedup
      # migration's comment claimed the survivor was "the one a reader has
      # been seeing", a determinism neither place had.
      #
      # ⚠️ The confidence clamp made ties the normal case for the hallucinating
      # answer it exists to handle: every out-of-range value becomes exactly
      # `1.0`. The same keys as the dedup, so the row that survives a collapse
      # is the row that was on top before it.
      # `desc_nulls_last`: an UNSCORED association (nil confidence) sorts BELOW
      # every scored one rather than being treated as the most or least confident.
      order_by: [desc_nulls_last: a.confidence, desc: a.visible, desc: a.created_at, asc: a.id],
      preload: [:book]
    )
    |> Repo.all()
  end

  @doc """
      How the most recent finished book-association pass for this post ended.

      ⛔ **The author was never told.** Every terminal path in the association
      worker counts itself under telemetry, which reaches a dashboard and
      reaches the author not at all — so a post whose pass failed renders
      exactly like one that was never tried, and the writer is left to guess
      whether the feature is broken or their post simply has no books in it.

      ⚖️ Returns `nil` when no pass has finished, which is deliberately
      distinct from `"no_books_found"`. A draft nobody has scanned yet and a
      completed scan that found nothing are different facts, and a reader told
      the second when the first is true has been told something false.

      ⚠️ Reads the LATEST row by creation, because the worker is retryable: an
      earlier `llm_error` followed by a successful retry must not keep
      reporting the failure.
  """
  @spec latest_association_outcome(Ecto.UUID.t()) :: String.t() | nil
  def latest_association_outcome(post_id) do
    from(l in CallLog,
      where: l.post_id == ^post_id,
      order_by: [desc: l.created_at],
      limit: 1,
      select: l.outcome
    )
    |> Repo.one()
  end

  @doc """
      Confirms a book association by setting `visible: true`.

      The caller must own the post. Returns `{:error,:not_found}` if the
      association does not exist or does not belong to the post.
  """
  @spec confirm_association(Post.t(), String.t()) ::
          {:ok, PostBookAssociation.t()} | {:error, atom()}
  def confirm_association(%Post{} = post, association_id) do
    case get_association_for_post(post.id, association_id) do
      nil ->
        {:error, :not_found}

      association ->
        association
        |> post_book_association_changeset(%{visible: true})
        |> Repo.update()
        |> tap_ok(fn assoc ->
          Events.emit_safe(%{
            event_type: "blog.association_confirmed",
            aggregate_type: "post_book_association",
            aggregate_id: assoc.id,
            payload: %{post_id: post.id, book_id: assoc.book_id}
          })
        end)
    end
  end

  @doc """
      Dismisses a book association by setting `visible: false`.

      The caller must own the post. Returns `{:error,:not_found}` if the
      association does not exist or does not belong to the post.
  """
  @spec dismiss_association(Post.t(), String.t()) ::
          {:ok, PostBookAssociation.t()} | {:error, atom()}
  def dismiss_association(%Post{} = post, association_id) do
    case get_association_for_post(post.id, association_id) do
      nil ->
        {:error, :not_found}

      association ->
        association
        |> post_book_association_changeset(%{visible: false})
        |> Repo.update()
        |> tap_ok(fn assoc ->
          Events.emit_safe(%{
            event_type: "blog.association_dismissed",
            aggregate_type: "post_book_association",
            aggregate_id: assoc.id,
            payload: %{post_id: post.id, book_id: assoc.book_id}
          })
        end)
    end
  end

  defp get_association_for_post(post_id, association_id) do
    Repo.get_by(PostBookAssociation, id: association_id, post_id: post_id)
  end

  @doc """
      Lists posts written by a user that are associated with a given book.

      Only returns posts with visible associations. Ordered by `published_at` descending.
  """
  @spec list_posts_for_book_by_user(String.t(), String.t()) :: [Post.t()]
  def list_posts_for_book_by_user(book_id, user_id) do
    from(p in Post,
      join: a in PostBookAssociation,
      on: a.post_id == p.id,
      where: a.book_id == ^book_id and a.visible == true and p.user_id == ^user_id,
      order_by: [desc: p.published_at],
      distinct: true
    )
    |> Repo.all()
  end

  @doc """
      The subset of `book_ids` that `user_id` has written about (visible
      association authored by them, drafts included) — the spine bookmark-ribbon
      signal, batched to one query per shelf. Empty input short-circuits.
      Returns a distinct list, not a `MapSet` — opaque `MapSet.t` in a
      cross-module contract trips dialyzer's opacity check on OTP 28.
  """
  @spec book_ids_with_user_writing(String.t(), [String.t()]) :: [String.t()]
  def book_ids_with_user_writing(_user_id, []), do: []

  def book_ids_with_user_writing(user_id, book_ids) do
    from(a in PostBookAssociation,
      join: p in Post,
      on: p.id == a.post_id,
      where: p.user_id == ^user_id and a.visible == true and a.book_id in ^book_ids,
      select: a.book_id,
      distinct: true
    )
    |> Repo.all()
  end

  @doc """
      Lists all comments for a post, with replies nested one level deep.
      Comments from users the viewer has blocked are silently excluded.
  """
  @spec list_comments(binary(), binary() | nil) :: [map()]
  def list_comments(post_id, viewer_id) do
    base =
      from(c in PostComment,
        where: c.post_id == ^post_id,
        order_by: [asc: c.created_at]
      )

    # Mutual block: hide a comment when a block exists between the viewer and its
    # author in EITHER direction. `op.blocked_pair/2` is the both-directions
    # authorisation gate (SECURITY DEFINER, GRANTed to stacks_app), so it sees
    # the reverse block the viewer's own RLS scope on `op.user_blocks` cannot —
    # which is why the one-directional `Social.blocked_user_ids` list could only
    # hide the people the viewer blocked, never the people who blocked the viewer.
    scoped =
      case viewer_id do
        nil ->
          base

        vid ->
          from(c in base,
            where: fragment("NOT op.blocked_pair(?, ?)", type(^vid, Ecto.UUID), c.author_id)
          )
      end

    all_comments = Repo.all(scoped)

    top_level = Enum.filter(all_comments, &is_nil(&1.parent_id))
    replies_by_parent = Enum.group_by(Enum.filter(all_comments, & &1.parent_id), & &1.parent_id)

    Enum.map(top_level, fn comment ->
      Map.put(comment, :replies, Map.get(replies_by_parent, comment.id, []))
    end)
  end

  @doc """
      Creates a comment on a published post.
      Returns `{:error,:post_not_found}` if the post doesn't exist or is not published.
      Returns `{:error,:parent_not_found}` if `parent_id` is given but doesn't exist on this post.
  """
  @spec create_comment(binary(), binary(), map()) ::
          {:ok, PostComment.t()}
          | {:error, :post_not_found | :parent_not_found | Ecto.Changeset.t()}
  def create_comment(post_id, author_id, attrs) do
    with {:post, %Post{published_at: pub} = _post} when not is_nil(pub) <-
           {:post, Repo.get(Post, post_id)},
         :ok <- validate_parent(attrs[:parent_id] || attrs["parent_id"], post_id) do
      attrs =
        attrs
        |> Map.new(fn {k, v} -> {to_string(k), v} end)
        |> Map.merge(%{"post_id" => post_id, "author_id" => author_id})

      changeset = comment_changeset(%PostComment{}, attrs)

      case Repo.insert(changeset) do
        {:ok, comment} ->
          Events.emit_safe(%{
            aggregate_id: post_id,
            aggregate_type: "blog_post",
            event_type: "post.comment_created",
            payload: %{comment_id: comment.id, author_id: author_id}
          })

          {:ok, comment}

        {:error, changeset} ->
          {:error, changeset}
      end
    else
      {:post, _} -> {:error, :post_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
      Deletes a comment. Post authors may delete any comment on their post.
      Commenters may delete their own comment.
  """
  @spec delete_comment(binary(), binary()) :: :ok | {:error, :not_found | :unauthorized}
  def delete_comment(comment_id, requester_id) do
    with %PostComment{} = comment <- Repo.get(PostComment, comment_id),
         %Post{} = post <- Repo.get(Post, comment.post_id) do
      if comment.author_id == requester_id or post.user_id == requester_id do
        {:ok, _} = Repo.delete(comment)
        :ok
      else
        {:error, :unauthorized}
      end
    else
      nil -> {:error, :not_found}
    end
  end

  # A draft needs only an owner. A title and body are required to PUBLISH
  # (see publish_post/2), not to save work in progress — an author titles the
  # piece when they are ready, not before they can save a sentence.
  @post_required_fields [:user_id]
  @post_optional_fields [
    :title,
    :body,
    :visibility,
    :visibility_group_id,
    :published_at,
    :syndicated
  ]

  @doc "Changeset for creating or updating a blog post."
  def post_changeset(post, attrs) do
    post
    |> cast(attrs, @post_required_fields ++ @post_optional_fields)
    |> blank_default(:title)
    |> blank_default(:body)
    |> validate_required(@post_required_fields)
    |> validate_inclusion(:visibility, Visibility.audience_levels())
  end

  # The title/body columns are NOT NULL; a draft left empty stores "" rather
  # than raising, so a missing field is an empty draft, never a 500.
  defp blank_default(changeset, field) do
    case get_field(changeset, field) do
      nil -> put_change(changeset, field, "")
      _ -> changeset
    end
  end

  @assoc_required_fields [:post_id, :book_id, :source]
  @assoc_optional_fields [:confidence, :reasoning, :visible]
  @assoc_valid_sources ~w(llm manual)

  @doc "Changeset for creating or updating a post-book association."
  def post_book_association_changeset(assoc, attrs) do
    assoc
    |> cast(attrs, @assoc_required_fields ++ @assoc_optional_fields)
    |> validate_required(@assoc_required_fields)
    |> validate_uuid(:book_id)
    # ⛔ A MALFORMED `book_id` MUST BE A CHANGESET ERROR, NOT A RAISE, AND IT
    # WAS A RAISE.
    #
    # `cast/3` leaves a non-UUID string on a `:binary_id` field untouched —
    # the type check happens at dump time — so `Repo.insert/1` raised
    # `Ecto.ChangeError: value "the one about the house" ... does not match type
    # :binary_id`. The worker catches `{:error, reason}` and carries on to the
    # next association; it cannot catch that, so **one malformed id from the
    # model took the whole job down and every other association in the same
    # response with it.** The same failure the FK constraint below was added to
    # prevent, arriving one layer earlier.
    #
    # ⚠️ Found by moving the association eval off a copy of these rules and
    # onto the real path. The eval had been scoring a candidate-list filter in
    # its own code, which dropped the malformed id before it could ever reach a
    # changeset.

    |> validate_inclusion(:source, @assoc_valid_sources)
    # ⛔ A CONFIDENCE OF 12.0 WOULD HAVE BEEN STORED AND SHOWN TO THE AUTHOR.
    #
    # The sibling column `discovered_sources.confidence` has had exactly this
    # validation since it was added; this one, added later, did not — so the
    # only bound was a clamp inside the JSON parser, which is correct for the
    # model's answer and silent about every other writer. The range is a fact
    # about the column, so it is also a CHECK at the database now.
    |> validate_number(:confidence, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 1.0)
    |> check_constraint(:confidence,
      name: :post_book_associations_confidence_in_range,
      message: "must be between 0 and 1"
    )
    # ⛔ A BOOK THAT DOES NOT EXIST IS AN ANSWER, NOT A CRASH.
    #
    # Without these the FK violation RAISES `Ecto.ConstraintError`, and the
    # likeliest failure of an LLM association is exactly this: the model names
    # a book id that is not in the catalogue. The association worker catches
    # `{:error, reason}` and carries on to the next association — it cannot
    # catch a raise, so one hallucinated id took the whole job down and the
    # other associations in the same response with it.
    #
    # ⚖️ `post_id` is here for symmetry rather than because it is reachable
    # today: a post deleted between the worker reading it and writing the
    # association is the same shape of race, and leaving one side unguarded
    # invites the question of why.
    |> foreign_key_constraint(:book_id)
    |> foreign_key_constraint(:post_id)
    |> unique_constraint([:post_id, :book_id],
      name: :post_book_associations_post_id_book_id_index,
      message: "already associated with this post"
    )

    # ⛔ THE SAME LESSON AS THE FK ABOVE, ONE CONSTRAINT ALONG. A model naming
    # the same book twice is as likely as one naming a book that does not
    # exist — likelier, for a post that discusses one book in two registers —
    # and without this the unique index RAISES, taking the whole job down and
    # the other associations in the same response with it. The worker handles
    # `{:error, changeset}` and carries on; it cannot handle a raise.
  end

  # ⚖️ Validates rather than casts, so the failure is a readable message on the
  # field instead of a dump-time raise. `Ecto.UUID.cast/1` is the same check
  # Ecto would eventually apply; doing it here is what makes it catchable.
  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case Ecto.UUID.cast(value) do
        {:ok, _} -> []
        :error -> [{field, "is not a valid identifier"}]
      end
    end)
  end

  defp check_ownership(%Post{user_id: owner_id}, %{id: user_id})
       when owner_id == user_id,
       do: :ok

  defp check_ownership(_post, _user), do: {:error, :unauthorized}

  defp validate_ceiling(child_visibility, parent_visibility) do
    case Visibility.validate_visibility_ceiling(child_visibility, parent_visibility, :post) do
      :ok ->
        :ok

      {:error, _reason} ->
        Visibility.emit_ceiling_rejection(:post)
        {:error, :visibility_ceiling}
    end
  end

  defp comment_changeset(comment, attrs) do
    comment
    |> cast(attrs, [:post_id, :author_id, :parent_id, :body])
    # The column has a NOW() default, but a default only fills the ROW — the
    # struct handed back from the insert carries a nil, and `create/2` serialises
    # that struct straight into its 201. So the reader who just posted a comment
    # got one with no timestamp, while everyone who loaded the thread afterwards
    # saw the real one. Same trap `Stacks.Feedback.submit/3` documents and avoids.
    |> put_change(:created_at, DateTime.utc_now())
    |> validate_required([:post_id, :author_id, :body])
    |> validate_length(:body, min: 1, max: 2000)
  end

  defp validate_parent(nil, _post_id), do: :ok

  defp validate_parent(parent_id, post_id) do
    case Repo.get(PostComment, parent_id) do
      %PostComment{post_id: ^post_id} -> :ok
      _ -> {:error, :parent_not_found}
    end
  end

  defp tap_ok({:ok, record}, fun) do
    fun.(record)
    {:ok, record}
  end

  defp tap_ok(error, _fun), do: error
end
