defmodule Stacks.Security.BlockedPairRlsGrantTest do
  @moduledoc """
      `op.blocked_pair/2` and the comment filter that leans on it, proven under
      the REAL `stacks_app` runtime role rather than the superuser the suite
      connects as.

      ⛔ WHY THIS EXISTS. Every test here connects as `postgres`, a SUPERUSER,
      which can EXECUTE any function regardless of grants. So the one thing that
      actually protects `op.blocked_pair/2` in production — it is owned by a
      login-less role, `REVOKE`d from `PUBLIC`, and `GRANT`ed to `stacks_app`
      alone — is exercised by NO test by default: a superuser would call it even
      if the grant were dropped. `Core.AppRole` drops the connection to
      `stacks_app` inside the sandbox transaction (and raises if the drop did not
      take), so the grant is what permits the call, exactly as in production. See
      `Stacks.RlsEnforcementTest` and `Stacks.Security.RlsGrantIsolationTest` for
      the same technique on other surfaces.

      WHAT IS PROVEN. Under the real role, with a viewer scope set via
      `Stacks.Scope.with_user/2` (the function RAISES when asked about two users
      neither of whom is the scoped viewer):

        * `op.blocked_pair/2` is CALLABLE and answers correctly for a blocked
          vs. an unblocked pair;
        * it is RECIPROCAL — it sees a block made AGAINST the viewer, the reverse
          block the viewer's own row-level-security scope on `op.user_blocks`
          cannot;
        * `Blog.list_comments/2` hides a blocked author's comment in EITHER
          direction while keeping everyone else's.

      ANTI-VACUITY is built in, not assumed: a boundary test proves the role
      really dropped (otherwise every assertion runs as a superuser and passes
      while measuring nothing); the blocked/unblocked pair distinguishes a `true`
      from a `false`; and the comment filter keeps the unblocked author (so it is
      not merely hiding everything) while dropping BOTH block directions (so a
      one-directional filter would red on the reverse case).
  """

  use Core.DataCase, async: false

  import Stacks.Factory

  alias Core.{AppRole, Repo}
  alias Ecto.Adapters.SQL
  alias Stacks.Blog
  alias Stacks.Scope

  # `op.blocked_pair/2`, called the way production calls it: string UUIDs cast to
  # `uuid`, on whatever connection/role the caller has already established.
  defp blocked_pair?(a, b) do
    %{rows: [[result]]} =
      SQL.query!(Repo, "SELECT op.blocked_pair($1::uuid, $2::uuid)", [a, b])

    result
  end

  describe "the probe drops to the real runtime role (anti-vacuity of everything below)" do
    # ⛔ Without this, a silently-ignored role switch would run every assertion
    # below as a superuser — which can EXECUTE any function regardless of the
    # grant this file claims to measure. `AppRole.as_app_role` already raises on
    # a failed switch; this states the boundary as an assertion so the file is
    # self-contained.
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
             "inside the probe the connection must be the non-superuser runtime role, or the " <>
               "grant and the raise this file measures are both bypassed"
    end
  end

  describe "op.blocked_pair/2 under the real stacks_app grant" do
    test "a block the viewer created is seen; an unblocked pair is not" do
      viewer = insert(:user)
      blocked = insert(:user)
      stranger = insert(:user)
      insert(:user_block, blocker: viewer, blocked: blocked)

      {blocked_result, unblocked_result} =
        Scope.with_user(viewer.id, fn ->
          AppRole.as_app_role(fn ->
            {blocked_pair?(viewer.id, blocked.id), blocked_pair?(viewer.id, stranger.id)}
          end)
        end)

      assert blocked_result == true,
             "the grant must let stacks_app call blocked_pair, and it must see the block the viewer made"

      # ⛔ ANTI-VACUITY: a function that returned true for every pair would pass
      # the assertion above while meaning nothing. The unblocked pair must be
      # false.
      assert unblocked_result == false,
             "an unblocked pair must be false — otherwise the true above is not discriminating"
    end

    test "it is reciprocal: a block made AGAINST the viewer is also seen" do
      viewer = insert(:user)
      blocker = insert(:user)
      # The block runs the OTHER way: `blocker` blocked `viewer`. The viewer's
      # own RLS scope on op.user_blocks cannot see this row; blocked_pair, as a
      # SECURITY DEFINER, can.
      insert(:user_block, blocker: blocker, blocked: viewer)

      result =
        Scope.with_user(viewer.id, fn ->
          AppRole.as_app_role(fn -> blocked_pair?(viewer.id, blocker.id) end)
        end)

      assert result == true,
             "blocked_pair must see a block made against the viewer, not only blocks the viewer made"
    end
  end

  describe "Blog.list_comments/2 filters reciprocally under the real role" do
    test "it hides a blocked author in EITHER direction and keeps everyone else" do
      viewer = insert(:user)
      friend = insert(:user)
      viewer_blocked = insert(:user)
      blocked_viewer = insert(:user)
      post = insert(:post)

      # One block each way around the viewer.
      insert(:user_block, blocker: viewer, blocked: viewer_blocked)
      insert(:user_block, blocker: blocked_viewer, blocked: viewer)

      insert(:post_comment, post: post, author: friend, body: "from a friend")

      insert(:post_comment,
        post: post,
        author: viewer_blocked,
        body: "from someone the viewer blocked"
      )

      insert(:post_comment,
        post: post,
        author: blocked_viewer,
        body: "from someone who blocked the viewer"
      )

      visible_author_ids =
        Scope.with_user(viewer.id, fn ->
          AppRole.as_app_role(fn ->
            Blog.list_comments(post.id, viewer.id)
            |> Enum.map(& &1.author_id)
          end)
        end)

      # Kept — so the filter is not simply hiding every comment (which would
      # satisfy both refutations below vacuously).
      assert friend.id in visible_author_ids,
             "an unblocked author's comment must remain visible"

      # Forward block: the viewer blocked them.
      refute viewer_blocked.id in visible_author_ids,
             "a comment from a user the viewer blocked must be hidden"

      # ⛔ ANTI-VACUITY for the reciprocal claim: a one-directional filter (hiding
      # only the people the viewer blocked) would leave THIS comment visible.
      refute blocked_viewer.id in visible_author_ids,
             "a comment from a user who blocked the viewer must also be hidden — the filter is reciprocal"
    end
  end
end
