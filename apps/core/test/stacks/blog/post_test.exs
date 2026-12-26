defmodule Stacks.Blog.PostTest do
  use Core.DataCase, async: true

  import Stacks.Factory

  alias Stacks.Blog
  alias Stacks.Blog.Post

  describe "post_changeset/2" do
    test "is valid with user, title, body, and visibility" do
      user = insert(:user)

      changeset =
        Blog.post_changeset(%Post{}, %{
          user_id: user.id,
          title: "My First Post",
          body: "Some markdown body.",
          visibility: "owner"
        })

      assert changeset.valid?
    end

    test "is valid WITHOUT a title — a draft may be untitled; it defaults to \"\"" do
      user = insert(:user)

      changeset =
        Blog.post_changeset(%Post{}, %{
          user_id: user.id,
          body: "Some markdown body.",
          visibility: "owner"
        })

      # Title is required to PUBLISH (publish_post/2), not to save a draft.
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :title) == ""
    end

    test "is valid WITHOUT a body; it defaults to \"\"" do
      user = insert(:user)

      changeset =
        Blog.post_changeset(%Post{}, %{
          user_id: user.id,
          title: "A Title",
          visibility: "owner"
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :body) == ""
    end

    test "is invalid with an unknown visibility value" do
      user = insert(:user)

      changeset =
        Blog.post_changeset(%Post{}, %{
          user_id: user.id,
          title: "A Title",
          body: "Some markdown body.",
          visibility: "invisible"
        })

      refute changeset.valid?
      assert %{visibility: [_ | _]} = errors_on(changeset)
    end

    test "published_at is nil by default (draft)" do
      user = insert(:user)

      changeset =
        Blog.post_changeset(%Post{}, %{
          user_id: user.id,
          title: "Draft Post",
          body: "Body text.",
          visibility: "owner"
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :published_at) == nil
    end
  end
end
