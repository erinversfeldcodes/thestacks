defmodule StacksWeb.CraftKnowledgeAdminController do
  @moduledoc """
      The owner's ingest surface for the SHARED craft-knowledge store (§4e).
      `POST /api/admin/craft-knowledge` takes `{title, format, content}`
      (content base64-encoded, like the §4a corpus import): the bytes are
      extracted on the CPU front door, chunked, embedded via the shared `/embed`
      path, and stored as PLATFORM content that grounds every user's sessions.

      Behind `:admin_owner` — the owner role is re-checked at the pipeline and the
      session must have cleared the second factor. Only the platform owner
      curates the shared craft corpus; a non-owner is turned away as a 404.

      The work is `Stacks.WritingAssistant.Craft`; this is only the HTTP boundary.
      The uploaded bytes are passed straight through to extraction, never stored.
  """

  use CoreWeb, :controller

  alias Stacks.WritingAssistant.Craft

  @doc "POST /api/admin/craft-knowledge"
  def create(conn, %{"title" => title, "format" => format, "content" => content_b64} = params) do
    case Base.decode64(content_b64) do
      {:ok, content} ->
        opts =
          case Map.get(params, "source_ref") do
            ref when is_binary(ref) and ref != "" -> [source_ref: ref]
            _ -> []
          end

        respond(conn, Craft.ingest_document(title, content, format, opts))

      :error ->
        conn |> put_status(400) |> json(%{error: "content must be base64-encoded"})
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(422)
    |> json(%{
      error: "missing_params",
      detail: "title, format and base64-encoded content are required"
    })
  end

  defp respond(conn, {:ok, %{source_title: title, chunks: chunks}}),
    do: conn |> put_status(201) |> json(%{source_title: title, chunks: chunks})

  defp respond(conn, {:error, {:unsupported_format, format}}),
    do: conn |> put_status(422) |> json(%{error: "unsupported_format", format: format})

  defp respond(conn, {:error, :no_text_extracted}),
    do: conn |> put_status(422) |> json(%{error: "no_text_extracted"})

  defp respond(conn, {:error, reason}) do
    # A transient extract/embed service failure is retryable; only a malformed or
    # wrong-dimension model response is a permanent reject (mirrors the §4a import).
    if retryable_ingest_error?(reason) do
      conn |> put_status(503) |> json(%{error: "embed_unavailable", retryable: true})
    else
      conn |> put_status(422) |> json(%{error: "ingest_failed"})
    end
  end

  defp retryable_ingest_error?({:unexpected_dim, _}), do: false
  defp retryable_ingest_error?({:vector_count_mismatch, _, _}), do: false
  defp retryable_ingest_error?({:malformed_embed_response, _}), do: false
  defp retryable_ingest_error?(_), do: true
end
