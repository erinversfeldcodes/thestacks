defmodule Stacks.WritingAssistant.EmbedderTest do
  # async: false — swaps the global :vision_client for a recording fake.
  use ExUnit.Case, async: false

  alias Stacks.WritingAssistant.Embedder

  defmodule RecordingClient do
    @moduledoc false
    # Records every call to the owning test process, and returns a vector per
    # text whose first value encodes the chunk's number, so order is observable.
    def call_vision("embed", %{texts: texts} = payload) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:embed_call, payload})
      fail_on = :persistent_term.get({__MODULE__, :fail_on_call}, nil)
      n = :persistent_term.get({__MODULE__, :counter})
      call_no = :counters.get(n, 1)
      :counters.add(n, 1, 1)

      if call_no == fail_on do
        {:error, :boom}
      else
        vectors =
          Enum.map(texts, fn t ->
            %{"values" => [String.to_integer(String.trim(t)) * 1.0 | List.duplicate(0.0, 1023)]}
          end)

        {:ok, %{"vectors" => vectors, "model" => "bge-m3", "dim" => 1024}}
      end
    end
  end

  setup do
    previous = Application.get_env(:core, :vision_client)
    Application.put_env(:core, :vision_client, RecordingClient)
    :persistent_term.put({RecordingClient, :owner}, self())
    :persistent_term.put({RecordingClient, :counter}, :counters.new(1, []))
    :persistent_term.erase({RecordingClient, :fail_on_call})

    on_exit(fn ->
      Application.put_env(:core, :vision_client, previous)
      :persistent_term.erase({RecordingClient, :owner})
    end)
  end

  # 512-char chunks, each a zero-padded number so chunk i is identifiable.
  defp text_of(n) do
    Enum.map_join(0..(n - 1), fn i ->
      String.pad_leading(Integer.to_string(i), 512, " ")
    end)
  end

  test "a document spanning several batches is embedded in order, across more than one call" do
    n = 150
    assert {:ok, %{chunks: chunks, vectors: vectors}} = Embedder.embed(text_of(n))

    calls = collect_calls()
    # Reds against the old single-call code, which made exactly one call.
    assert length(calls) > 1
    assert Enum.map(calls, &length(&1.texts)) |> Enum.sum() == n
    assert Enum.all?(calls, &(length(&1.texts) <= 64))

    assert length(chunks) == n
    assert length(vectors) == n

    # Vector i must belong to chunk i: first value encodes the chunk number.
    assert Enum.map(vectors, fn %{"values" => [v | _]} -> trunc(v) end) ==
             Enum.to_list(0..(n - 1))
  end

  test "a failing batch surfaces which batch failed" do
    :persistent_term.put({RecordingClient, :fail_on_call}, 1)

    assert {:error, {:embed_batch_failed, 1, :boom}} = Embedder.embed(text_of(150))
  end

  defp collect_calls(acc \\ []) do
    receive do
      {:embed_call, payload} -> collect_calls([payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
