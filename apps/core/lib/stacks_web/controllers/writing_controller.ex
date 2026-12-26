defmodule StacksWeb.WritingController do
  @moduledoc """
      The consent-gated path for the author's own writing corpus: importing an
      unpublished document and annotating it. The work is
      `Stacks.WritingAssistant.Corpus`; this controller is the HTTP boundary.

      The whole controller is gated on the `writing_assistant` consent, so an
      import or annotation cannot land before the author has opted in — and the
      uploaded bytes are passed straight through to extraction, never persisted.
  """

  use CoreWeb, :controller

  plug StacksWeb.Plugs.ConsentCheck, feature: "writing_assistant"

  alias Stacks.Accounts.Guardian
  alias Stacks.WritingAssistant.Corpus

  def import(conn, %{"title" => title, "format" => format, "content" => content_b64}) do
    user = Guardian.Plug.current_resource(conn)

    case Base.decode64(content_b64) do
      {:ok, content} ->
        respond_import(conn, Corpus.import_document(user.id, title, content, format))

      :error ->
        conn |> put_status(400) |> json(%{error: "content must be base64-encoded"})
    end
  end

  def annotate_work(conn, %{"work_id" => work_id} = params) do
    user = Guardian.Plug.current_resource(conn)

    with {:ok, attrs} <- annotation_attrs(params),
         {:ok, annotation} <- Corpus.annotate_work(user.id, work_id, attrs) do
      conn |> put_status(201) |> json(%{annotation_id: annotation.id})
    else
      error -> annotate_error(conn, error)
    end
  end

  def annotate_chunk(conn, %{"embedding_id" => embedding_id} = params) do
    user = Guardian.Plug.current_resource(conn)

    with {:ok, attrs} <- annotation_attrs(params),
         {:ok, annotation} <- Corpus.annotate_chunk(user.id, embedding_id, attrs) do
      conn |> put_status(201) |> json(%{annotation_id: annotation.id})
    else
      error -> annotate_error(conn, error)
    end
  end

  defp annotate_error(conn, {:error, :invalid_exemplar}),
    do: conn |> put_status(422) |> json(%{error: "invalid_exemplar_quality"})

  defp annotate_error(conn, {:error, :not_found}),
    do: conn |> put_status(404) |> json(%{error: "not_found"})

  def works(conn, _params) do
    user = Guardian.Plug.current_resource(conn)
    json(conn, %{works: Enum.map(Corpus.list_works(user.id), &render_work/1)})
  end

  def chunks(conn, %{"work_id" => work_id}) do
    user = Guardian.Plug.current_resource(conn)
    json(conn, %{chunks: Enum.map(Corpus.list_chunks(user.id, work_id), &render_chunk/1)})
  end

  defp render_work(w) do
    %{
      id: w.id,
      title: w.title,
      source_format: w.source_format,
      imported_at: w.imported_at,
      chunk_count: w.chunk_count,
      tags: w.tags,
      exemplar_quality: w.exemplar_quality,
      do_not_retrieve: w.do_not_retrieve,
      note: w.note
    }
  end

  defp render_chunk(c) do
    %{
      id: c.id,
      chunk_index: c.chunk_index,
      chunk_text: c.chunk_text,
      char_start: c.char_start,
      char_end: c.char_end,
      tags: c.tags,
      exemplar_quality: c.exemplar_quality,
      do_not_retrieve: c.do_not_retrieve,
      note: c.note
    }
  end

  defp respond_import(conn, {:ok, %{work: work, chunks: chunks}}),
    do: conn |> put_status(201) |> json(%{work_id: work.id, chunks: chunks})

  defp respond_import(conn, {:error, {:unsupported_format, format}}),
    do: conn |> put_status(422) |> json(%{error: "unsupported_format", format: format})

  defp respond_import(conn, {:error, :no_text_extracted}),
    do: conn |> put_status(422) |> json(%{error: "no_text_extracted"})

  defp respond_import(conn, {:error, reason}) do
    if retryable_import_error?(reason) do
      # A transient embed/vision failure (the service was slow or down — the
      # cold-Modal case that used to 500 on a pinned DB connection) is RETRYABLE:
      # tell the client to try again rather than treat it as a permanent reject.
      conn |> put_status(503) |> json(%{error: "embed_unavailable", retryable: true})
    else
      conn |> put_status(422) |> json(%{error: "import_failed"})
    end
  end

  # Only the DATA-shape errors from `Embedder.embed` (the model returned a
  # malformed or wrong-dimension response) are permanent; every other embed-path
  # failure is a transient service error the client can retry.
  defp retryable_import_error?({:unexpected_dim, _}), do: false
  defp retryable_import_error?({:vector_count_mismatch, _, _}), do: false
  defp retryable_import_error?({:malformed_embed_response, _}), do: false
  defp retryable_import_error?(_), do: true

  defp annotation_attrs(params) do
    case validate_exemplar(Map.get(params, "exemplar_quality")) do
      {:ok, exemplar} ->
        {:ok,
         %{
           tags: Map.get(params, "tags", []),
           exemplar_quality: exemplar,
           do_not_retrieve: Map.get(params, "do_not_retrieve", false),
           note: Map.get(params, "note")
         }}

      :error ->
        {:error, :invalid_exemplar}
    end
  end

  # exemplar_quality is an optional 1..5 mark (5 = most exemplary); anything else
  # from the client is rejected rather than stored as an out-of-range integer.
  defp validate_exemplar(nil), do: {:ok, nil}
  defp validate_exemplar(q) when is_integer(q) and q >= 1 and q <= 5, do: {:ok, q}

  defp validate_exemplar(q) when is_binary(q) do
    case Integer.parse(q) do
      {n, ""} when n >= 1 and n <= 5 -> {:ok, n}
      _ -> :error
    end
  end

  defp validate_exemplar(_), do: :error
end
