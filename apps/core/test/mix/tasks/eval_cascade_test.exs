defmodule Mix.Tasks.Eval.CascadeTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Eval.Cascade

  @book %{expect_book: true, expect_isbn: nil}

  defp resolved(titles, isbns \\ []) do
    books =
      Enum.map(titles, fn t ->
        %{title: t, editions: Enum.map(isbns, &%{isbn: &1})}
      end)

    {:ok, %{resolved: books}}
  end

  describe "judge/2 — multi-book identification" do
    # The regression this file exists to pin: expect_titles was read by
    # eval.vision alone, so a multi-book cascade case passed if ANYTHING
    # resolved — "Either/Or" displacing "The Idiot" sailed through.
    test "a displaced expected title fails the case and is NAMED" do
      item = Map.put(@book, :expect_titles, ["The Idiot", "Klara and the Sun"])
      verdict = Cascade.judge(item, resolved(["Either/Or", "Klara and the Sun"]))

      refute verdict.ok
      assert verdict.detail =~ "titles=1/2"
      assert verdict.detail =~ ~s(missing=["The Idiot"])
    end

    test "all expected titles resolved passes" do
      item = Map.put(@book, :expect_titles, ["The Idiot", "Klara and the Sun"])
      verdict = Cascade.judge(item, resolved(["The Idiot: A Novel", "Klara and the Sun"]))

      assert verdict.ok
      assert verdict.detail =~ "titles=2/2"
    end

    test "an entry's edition alternates count as a match" do
      item = Map.put(@book, :expect_titles, [["The Idiot", "Idioten"]])
      assert Cascade.judge(item, resolved(["Idioten"])).ok
    end

    test "a case without expect_titles is unaffected" do
      assert Cascade.judge(@book, resolved(["Anything"])).ok
    end

    test "a non-book that resolves books fails" do
      refute Cascade.judge(%{expect_book: false}, resolved(["Ghost"])).ok
    end

    test "a non-book with no identification passes" do
      assert Cascade.judge(%{expect_book: false}, {:error, :not_a_book}).ok
      assert Cascade.judge(%{expect_book: false}, {:error, :isbn_not_found}).ok
    end

    test "a real book with no identification fails" do
      refute Cascade.judge(@book, {:error, :isbn_not_found}).ok
      refute Cascade.judge(@book, {:error, :not_a_book}).ok
    end

    test "expect_isbn must be among the resolved editions" do
      item = Map.put(@book, :expect_isbn, "9780000000001")
      assert Cascade.judge(item, resolved(["T"], ["9780000000001"])).ok
      refute Cascade.judge(item, resolved(["T"], ["9780000000002"])).ok
    end
  end

  describe "only_cases/2 — the E2E-fixture selector" do
    @corpus [%{name: "a"}, %{name: "b"}, %{name: "c"}]

    test "nil selects the whole corpus" do
      assert Cascade.only_cases(@corpus, nil) == @corpus
    end

    test "selects exactly the named cases, whitespace-tolerant" do
      assert Cascade.only_cases(@corpus, "c, a") |> Enum.map(& &1.name) == ["a", "c"]
    end

    test "an unknown name is a loud failure, not an empty pass" do
      assert_raise Mix.Error, ~r/unknown case\(s\): nope/, fn ->
        Cascade.only_cases(@corpus, "a,nope")
      end
    end
  end

  describe "gate_cases/1 — every selected case must pass" do
    test "all passing is quiet" do
      assert Cascade.gate_cases([%{name: "a", ok: true}]) == :ok
    end

    test "any failure raises and names the case with its detail" do
      results = [
        %{name: "a", ok: true},
        %{name: "mixed_text", ok: false, detail: "titles=3/4 missing=[\"The Idiot\"]"}
      ]

      assert_raise Mix.Error, ~r/mixed_text: titles=3\/4/, fn ->
        Cascade.gate_cases(results)
      end
    end

    test "an unscored case (no detail) still fails the gate" do
      assert_raise Mix.Error, ~r/1 selected case\(s\) FAILED/, fn ->
        Cascade.gate_cases([%{name: "x", ok: false, via: :none}])
      end
    end
  end
end
