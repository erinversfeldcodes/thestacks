defmodule StacksWeb.WritingControllerTest do
  use CoreWeb.ConnCase, async: false

  import Stacks.Factory
  import Ecto.Query

  alias Core.Repo
  alias Stacks.Accounts.Guardian
  alias Stacks.AI.MockClient
  alias Stacks.GDPR.Consent
  alias Stacks.WritingAssistant.{Corpus, Embedding, ImportedWork}

  @content_b64 Base.encode64("the raw bytes are never persisted")

  defp authed(conn, user) do
    {:ok, token, _} = Guardian.encode_and_sign(user)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  describe "POST /api/writing/import" do
    test "with writing_assistant consent: ingests and returns the work", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/import", %{
          title: "Manuscript",
          format: "txt",
          content: @content_b64
        })

      assert %{"work_id" => work_id, "chunks" => chunks} = json_response(conn, 201)
      assert chunks > 0
      assert Repo.get(ImportedWork, work_id)

      assert Repo.aggregate(
               from(e in Embedding,
                 where: e.source_type == "imported_work" and e.source_id == ^work_id
               ),
               :count
             ) > 0
    end

    test "WITHOUT writing_assistant consent: 403, and ingests nothing", %{conn: conn} do
      user = insert(:user)

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/import", %{title: "M", format: "txt", content: @content_b64})

      assert json_response(conn, 403)
      assert Repo.aggregate(ImportedWork, :count) == 0
    end

    test "unsupported format: 422", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/import", %{title: "M", format: "rtf", content: @content_b64})

      assert %{"error" => "unsupported_format"} = json_response(conn, 422)
    end

    test "a transient embed failure returns a retryable 503, not a bare error", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      # the cold-Modal case: the embed service is momentarily unavailable
      MockClient.put_response("embed", {:error, :circuit_open})

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/import", %{title: "M", format: "txt", content: @content_b64})

      assert %{"error" => "embed_unavailable", "retryable" => true} = json_response(conn, 503)
      assert Repo.aggregate(ImportedWork, :count) == 0
    end

    # ⛔ ANTI-VACUITY for the case above: a PERMANENT embed-data error must stay a
    # 422, so the 503 is the retryable CLASSIFICATION, not a blanket status.
    test "a malformed embed response is a permanent 422, not retryable", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      MockClient.put_response("embed", {:ok, %{"garbage" => true}})

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/import", %{title: "M", format: "txt", content: @content_b64})

      assert %{"error" => "import_failed"} = json_response(conn, 422)
    end
  end

  describe "POST /api/writing/works/:work_id/annotations" do
    test "records a do-not-retrieve annotation on an imported work", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")

      # Set the work up through the context so the single CSRF-proof conn the
      # ConnCase seeds is free for the annotation POST (recycling/rebuilding it
      # drops that proof and the CSRF plug 403s — /writing is not path-exempt).
      {:ok, %{work: work}} = Corpus.import_document(user.id, "W", "a draft", "md")

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/works/#{work.id}/annotations", %{
          tags: ["exemplar"],
          do_not_retrieve: true
        })

      assert %{"annotation_id" => _} = json_response(conn, 201)
    end

    test "accepts a valid exemplar_quality (1..5)", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      {:ok, %{work: work}} = Corpus.import_document(user.id, "W", "a draft", "md")

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/works/#{work.id}/annotations", %{exemplar_quality: 4})

      assert %{"annotation_id" => _} = json_response(conn, 201)
    end

    test "rejects an out-of-range exemplar_quality with 422", %{conn: conn} do
      user = insert(:user)
      Consent.grant_consent(user.id, "writing_assistant")
      {:ok, %{work: work}} = Corpus.import_document(user.id, "W", "a draft", "md")

      conn =
        conn
        |> authed(user)
        |> post("/api/writing/works/#{work.id}/annotations", %{exemplar_quality: 9})

      assert %{"error" => "invalid_exemplar_quality"} = json_response(conn, 422)
    end

    test "rejects annotating another user's work with 404", %{conn: conn} do
      owner = insert(:user)
      intruder = insert(:user)
      Consent.grant_consent(intruder.id, "writing_assistant")
      {:ok, %{work: work}} = Corpus.import_document(owner.id, "W", "a draft", "md")

      conn =
        conn
        |> authed(intruder)
        |> post("/api/writing/works/#{work.id}/annotations", %{tags: ["x"]})

      assert %{"error" => "not_found"} = json_response(conn, 404)
    end
  end
end
