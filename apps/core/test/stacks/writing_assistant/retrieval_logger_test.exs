defmodule Stacks.WritingAssistant.RetrievalLoggerTest do
  @moduledoc """
      Records what a retrieval DID — span count, ids and scores — never the
      author's query or the retrieved text (§4b), and the proof that the
      grounded-rate metric LANDS rather than merely firing: the value is read
      back out of `PromEx.get_metrics/1`, which is the exact text `MetricsPusher`
      POSTs, because a firing test cannot tell a working counter from one that
      reaches no store — a declared metric that never reaches the exporter is the
      shape this project shipped blank once.
  """
  use Core.DataCase, async: false

  import Stacks.Factory

  alias Core.Repo
  alias Stacks.WritingAssistant.{RetrievalLog, RetrievalLogger}

  # A retrieval result the way `Retrieval.retrieve/3` returns it — the chunk
  # text rides along and must NOT reach any column.
  defp result(score),
    do: %{id: Ecto.UUID.generate(), score: score, chunk_text: "secret corpus prose xyzzy"}

  describe "record/2 persistence" do
    test "writes one row with the span count, ids and scores — never the query or the text" do
      session = insert(:blog_assistant_session)

      {:ok, row} = RetrievalLogger.record(session.id, [result(0.91), result(0.77)])

      assert row.session_id == session.id
      assert length(row.retrieved_ids) == 2
      assert Enum.map(row.scores, &Float.round(&1, 2)) == [0.91, 0.77]
      assert row.turn_index == 0

      # §4b: the author's prompt is never written, whatever a caller framed.
      assert is_nil(row.query)

      # LEAK CHECK: no column carries the retrieved chunk text.
      values = row |> Map.from_struct() |> Map.values()

      refute Enum.any?(values, &(is_binary(&1) and &1 =~ "xyzzy")),
             "a column leaked the retrieved corpus text into the retrieval log"
    end

    test "turn_index counts prior retrievals in the same session" do
      session = insert(:blog_assistant_session)

      {:ok, first} = RetrievalLogger.record(session.id, [result(0.5)])
      {:ok, second} = RetrievalLogger.record(session.id, [result(0.5)])

      assert first.turn_index == 0
      assert second.turn_index == 1
    end

    test "an empty (ungrounded) retrieval still writes a row — the drift signal, not an error" do
      session = insert(:blog_assistant_session)

      {:ok, row} = RetrievalLogger.record(session.id, [])

      assert row.retrieved_ids == []
      assert row.scores == []
    end

    test "a nil session records the retrieval but persists no row" do
      assert :ok = RetrievalLogger.record(nil, [result(0.5)])
      assert Repo.aggregate(RetrievalLog, :count) == 0
    end
  end

  describe "the grounded-rate metric lands in the store" do
    test "the retrieval count comes back out of PromEx tagged grounded after a retrieval fires" do
      session = insert(:blog_assistant_session)

      before = grounded_count("true")
      {:ok, _} = RetrievalLogger.record(session.id, [result(0.9)])
      after_count = grounded_count("true")

      scraped = scrape()

      assert scraped =~ "stacks_writing_assistant_retrieval_count_total",
             "the series is absent from the text MetricsPusher POSTs — a declared " <>
               "metric that never reaches the exporter is the shape this project shipped blank once"

      # ⬛ THE VALUE, not merely the name. `>=` because PromEx's registry is
      # process-global and a concurrent retrieval could land inside the window;
      # a counter never decrements, so one landed increment is the floor.
      assert after_count >= before + 1,
             "a grounded retrieval fired but the grounded=true counter did not move " <>
               "(#{before} -> #{after_count}) — a firing event is not a landed metric"
    end
  end

  defp scrape do
    Process.sleep(50)
    output = PromEx.get_metrics(Core.PromEx)
    refute output == :prom_ex_down, "Core.PromEx must be running for this test"
    output
  end

  defp grounded_count(value) do
    scrape()
    |> String.split("\n")
    |> Enum.filter(fn line ->
      String.starts_with?(line, "stacks_writing_assistant_retrieval_count_total{") and
        String.contains?(line, ~s(grounded="#{value}"))
    end)
    |> Enum.map(fn line ->
      case Regex.run(~r/\}\s+([0-9.e+]+)\s*$/, line) do
        [_, v] -> v |> Float.parse() |> elem(0) |> round()
        _ -> 0
      end
    end)
    |> Enum.sum()
  end
end
