defmodule StacksWeb.CraftKnowledgeAdminControllerTest do
  @moduledoc """
      The owner's craft-knowledge ingest endpoint, driven through the REAL
      `:admin_owner` pipeline (owner role + MFA-verified session). Proves the
      owner can ingest, that a non-owner is turned away as a 404 (never 403,
      never the MFA prompt), and that the stored chunks are platform-scoped.
  """
  use CoreWeb.ConnCase, async: false

  import Stacks.Factory
  import Ecto.Query

  alias Core.Repo
  alias Stacks.Accounts.Guardian
  alias Stacks.Admin.SessionContext
  alias Stacks.WritingAssistant.CraftKnowledge

  @content Base.encode64("the mock extractor returns a fixed craft text for this document")

  defp admin_session(conn, user) do
    {:ok, session} = SessionContext.create(user, "127.0.0.1", Core.Application.boot_id())
    {:ok, _session} = SessionContext.mark_mfa_verified(session)
    {:ok, token, _} = Guardian.encode_and_sign(user)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  defp admin_session_unverified(conn, user) do
    {:ok, _session} = SessionContext.create(user, "127.0.0.1", Core.Application.boot_id())
    {:ok, token, _} = Guardian.encode_and_sign(user)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  defp as_owner(conn), do: admin_session(conn, insert(:owner_user))

  defp with_app_role!, do: Repo.query!("SET LOCAL ROLE stacks_app")

  test "the owner ingests a craft document and chunks are stored platform-wide", %{conn: conn} do
    conn = as_owner(conn)

    created =
      post(conn, "/api/admin/craft-knowledge", %{
        "title" => "On Writing Well",
        "format" => "txt",
        "content" => @content,
        "source_ref" => "Zinsser"
      })

    assert %{"source_title" => "On Writing Well", "chunks" => n} = json_response(created, 201)
    assert n > 0

    rows = Repo.all(from(c in CraftKnowledge, where: c.source_title == "On Writing Well"))
    assert length(rows) == n
    assert hd(rows).source_ref == "Zinsser"
  end

  test "a non-base64 body is a 400", %{conn: conn} do
    conn = as_owner(conn)

    resp =
      post(conn, "/api/admin/craft-knowledge", %{
        "title" => "x",
        "format" => "txt",
        "content" => "not base64!!"
      })

    assert json_response(resp, 400)["error"] =~ "base64"
  end

  test "an unsupported format is a 422", %{conn: conn} do
    conn = as_owner(conn)

    resp =
      post(conn, "/api/admin/craft-knowledge", %{
        "title" => "x",
        "format" => "rtf",
        "content" => @content
      })

    assert %{"error" => "unsupported_format", "format" => "rtf"} = json_response(resp, 422)
  end

  describe "the owner gate" do
    test "a non-owner is refused as a 404, never the MFA prompt", %{conn: conn} do
      conn = admin_session_unverified(conn, insert(:user))
      with_app_role!()

      conn =
        post(conn, "/api/admin/craft-knowledge", %{
          "title" => "x",
          "format" => "txt",
          "content" => @content
        })

      assert conn.status == 404
      assert json_response(conn, 404) == %{"error" => "not_found"}
    end
  end
end
