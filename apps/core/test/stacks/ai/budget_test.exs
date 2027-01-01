defmodule Stacks.AI.BudgetTest do
  @moduledoc """
      That the ceiling is still there after the node that was counting is gone.

      ⛔ WHAT CHANGED, AND WHY THESE TESTS LOOK DIFFERENT. They used to drive the
      GenServer's internal protocol directly — `GenServer.call(pid,
      {:check_budget, …})` — which is not what production calls and not where the
      decision lives any more. `Stacks.AI.Client` calls
      `Budget.check_budget/1` and `record_cost/2`, so those are what is
      tested here.

      ⚠️ A test that drives the internal message instead of the public function
      can pass while the public function is broken or absent, which is the
      shape of a test guarding a copy of the thing it means to guard.
  """
  use Core.DataCase, async: false

  alias Stacks.AI.Budget
  alias Stacks.AI.Spend

  setup do
    # The default limits, so the numbers below read against something stated.
    Application.put_env(:core, :ai_budget,
      daily_limit_cents: 500,
      monthly_limit_cents: 5_000
    )

    on_exit(fn ->
      Application.delete_env(:core, :ai_budget)
    end)

    :ok
  end

  describe "check_budget/1" do
    test "allows a provider that has spent nothing" do
      assert :ok == Budget.check_budget(:together)
    end

    test "allows a provider under its daily limit" do
      :ok = Budget.record_cost(:together, 10_000_000)

      assert :ok == Budget.check_budget(:together)
    end

    test "refuses a provider at its daily limit" do
      :ok = Budget.record_cost(:together, 60_000_000)

      assert {:error, :daily_limit_exceeded} == Budget.check_budget(:together)
    end

    test "refuses a provider at its monthly limit" do
      :ok = Budget.record_cost(:together, 600_000_000)

      assert {:error, :monthly_limit_exceeded} == Budget.check_budget(:together)
    end

    # ⛔ THE CASE THE PERSISTENCE EXISTS FOR, AND THE ONE NO VERSION OF THIS
    # SUITE COULD STATE BEFORE.
    #
    # The totals used to live in GenServer state, so a restarted process — a
    # redeployed or scaled-to-zero node — came back believing nothing had been
    # spent. The ceiling was restored by idling, invisibly, and the only way to
    # exceed a daily cap was to stay busy enough to stay alive.
    test "a restart does not restore the budget" do
      :ok = Budget.record_cost(:together, 60_000_000)
      assert {:error, :daily_limit_exceeded} == Budget.check_budget(:together)

      # Whatever process was holding a view of this is now gone.
      if pid = Process.whereis(Budget) do
        Process.exit(pid, :kill)
      end

      assert {:error, :daily_limit_exceeded} == Budget.check_budget(:together),
             "the budget came back after the process died — which is the defect: " <>
               "a ceiling restored by a restart is not a ceiling"
    end

    # ⚠️ The decision must not need the GenServer at all. If it did, a node
    # whose tracker had crashed would answer ":ok" to everything — failing OPEN
    # on the one check whose job is to refuse.
    test "the decision does not depend on the tracker process running" do
      :ok = Budget.record_cost(:together, 60_000_000)

      if pid = Process.whereis(Budget) do
        Process.exit(pid, :kill)
        refute Process.alive?(pid)
      end

      assert {:error, :daily_limit_exceeded} == Budget.check_budget(:together)
    end

    # ⚖️ The limits used to be GLOBAL totals, so one provider's spend refused
    # another provider's requests — which is not what a per-provider budget
    # means.
    test "one provider's spend does not refuse another's requests" do
      :ok = Budget.record_cost(:together, 60_000_000)

      assert {:error, :daily_limit_exceeded} == Budget.check_budget(:together)
      assert :ok == Budget.check_budget(:modal)
    end
  end

  describe "record_cost/2" do
    test "accumulates across calls" do
      :ok = Budget.record_cost(:together, 10_000_000)
      :ok = Budget.record_cost(:together, 20_000_000)

      assert Spend.spent(:together, :daily) == 30_000_000
    end

    test "meters each provider separately" do
      :ok = Budget.record_cost(:together, 10_000_000)
      :ok = Budget.record_cost(:modal, 20_000_000)

      assert Spend.spent(:together, :daily) == 10_000_000
      assert Spend.spent(:modal, :daily) == 20_000_000
    end

    # ⚠️ The ledger write happens in the CALLER's process, not in the
    # GenServer's — a `cast` is fire-and-forget, and the durable note of a
    # charge that has already been made should not depend on a mailbox.
    test "the charge is recorded even with no tracker process running" do
      if pid = Process.whereis(Budget) do
        Process.exit(pid, :kill)
      end

      assert :ok == Budget.record_cost(:together, 25_000_000)
      assert Spend.spent(:together, :daily) == 25_000_000
    end
  end

  describe "the spend gauge" do
    setup do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:stacks, :budget, :spend],
        fn _event, measurements, metadata, _ ->
          send(parent, {:spend_gauge, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      :ok
    end

    # ⛔ THE GAUGE REPORTS THE LEDGER, NOT THE EVENT STREAM.
    #
    # The pre-existing spend series is a `sum` over `cost_recorded` events,
    # which accumulates what the application happened to emit. That is not what
    # refuses a request: a dropped event, a restart mid-charge or a retention
    # sweep moves one and not the other, and a dashboard showing the wrong one
    # says a provider has budget left when it does not.
    test "it carries the totals the decision was made from" do
      :ok = Budget.record_cost(:together, 12_000_000)

      assert :ok = Budget.check_budget(:together)

      # ⚠️ "together", not "other". This used to pin the bounded-label fallback
      # on the one provider the work exists to meter, because
      # `@telemetry_providers` did not declare it — so a dashboard legend
      # reading "today — other" was expected behaviour. A test that asserts the
      # signal instead of acting on it is the failure mode here.
      assert_receive {:spend_gauge, %{daily_cents: 120, monthly_cents: 120},
                      %{provider: "together"}}
    end

    # ⬛ ANTI-VACUITY: a second charge must move the gauge. Without this, a
    # hardcoded zero measurement would satisfy the case above whenever nothing
    # had been spent.
    test "it moves when more is spent" do
      :ok = Budget.record_cost(:together, 12_000_000)
      assert :ok = Budget.check_budget(:together)
      assert_receive {:spend_gauge, %{daily_cents: 120}, _}

      :ok = Budget.record_cost(:together, 3_000_000)
      assert :ok = Budget.check_budget(:together)

      assert_receive {:spend_gauge, %{daily_cents: 150}, _},
                     100,
                     "the gauge did not follow the ledger — a gauge that does not move " <>
                       "is indistinguishable from a provider that is not spending"
    end

    # ⚠️ Emitted on a REFUSAL too. A gauge that stops updating at the ceiling
    # goes flat exactly when someone is looking at it to find out why calls are
    # being declined.
    test "it is emitted when the budget refuses" do
      :ok = Budget.record_cost(:together, 60_000_000)

      assert {:error, :daily_limit_exceeded} = Budget.check_budget(:together)

      assert_receive {:spend_gauge, %{daily_cents: 600}, _}
    end
  end

  describe "the gauge in the metrics store" do
    # ⛔ A FIRING TEST IS NOT A STORE READ-BACK, AND THIS PROJECT HAS ALREADY
    # PAID FOR THE DIFFERENCE.
    #
    # The whole observability stack once shipped structurally complete, tests
    # green, and blank: every emit was covered, every metric was declared, and
    # no sample ever reached the store. So the question this block asks is not
    # "did the event fire" but "does the value come back out of the thing that
    # gets pushed".
    #
    # ⚖️ `PromEx.get_metrics/1` is exactly the text `MetricsPusher` POSTs to
    # VictoriaMetrics — the same bytes, read at the same seam. That proves the
    # series is registered, labelled and carries the ledger's number. It does
    # NOT prove the POST arrives, which needs the deployed stack and is the
    # remaining half of this work.
    @tag :metrics_registry
    test "the daily spend series comes back out of PromEx with the ledger's value" do
      :ok = Budget.record_cost(:together, 13_700_000)
      assert :ok = Budget.check_budget(:together)

      scraped = PromEx.get_metrics(Core.PromEx)

      assert is_binary(scraped),
             "PromEx returned #{inspect(scraped)} — the exporter is not assembled, so " <>
               "nothing could be pushed whatever the emits did"

      assert scraped =~ "stacks_budget_spend_daily_cents",
             "the series is absent from the text that gets pushed — a declared metric " <>
               "that never reaches the exporter is the shape this project shipped blank once"

      # ⬛ THE VALUE, not merely the name. A series present with no sample is
      # exactly what a green firing test cannot distinguish from a working one.
      #
      # ⚠️ EVERY sample line is searched, not the first one, and that is not
      # fussiness: PromEx's registry is process-global while the ledger is
      # sandboxed per test, so other tests leave their own providers' samples
      # in the same series. Taking the first line found `provider="modal"` at
      # 0 and reported a working gauge as broken — which is the failure mode
      # where a true assertion is attached to the wrong row.
      lines =
        scraped
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "stacks_budget_spend_daily_cents{"))

      assert lines != [], "the series has a declaration but no sample line"

      assert Enum.any?(lines, &(&1 =~ "137")),
             "no sample carries the ledger's 137 cents; the lines were:\n" <>
               Enum.join(lines, "\n")
    end
  end

  describe "the pre-breach allowance alert" do
    setup do
      handler = "allowance-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:stacks, :budget, :allowance_warning],
        fn _event, measurements, metadata, pid ->
          send(pid, {:allowance_warning, measurements, metadata})
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      :ok
    end

    # Daily cap is 500 cents = 50_000_000 micro-cents; default alert_pct 0.8, so
    # the band is [40_000_000, 50_000_000). 45_000_000 (= $4.50 of $5) sits in it.
    test "warns when spend is in the band below a cap but above alert_pct" do
      :ok = Budget.record_cost(:together, 45_000_000)

      assert :ok == Budget.check_budget(:together)
      assert_receive {:allowance_warning, measurements, %{type: :daily, provider: "together"}}
      assert measurements.pct >= 0.8 and measurements.pct < 1.0
    end

    # ⬛ ANTI-VACUITY both ways: below the threshold, and at/above the hard cap.
    test "does not warn below the alert threshold" do
      # $1 of $5 = 20%, well under 80%.
      :ok = Budget.record_cost(:together, 10_000_000)

      assert :ok == Budget.check_budget(:together)
      refute_receive {:allowance_warning, _, %{type: :daily}}
    end

    test "does not warn once the hard cap is hit — that is a refusal, not a warning" do
      # $6 of $5 — over the cap, so outside the [threshold, limit) band.
      :ok = Budget.record_cost(:together, 60_000_000)

      assert {:error, :daily_limit_exceeded} == Budget.check_budget(:together)
      refute_receive {:allowance_warning, _, %{type: :daily}}
    end

    # The threshold is env/config-driven, not hard-coded: lower alert_pct and a
    # spend that did NOT warn at 0.8 now warns.
    test "alert_pct is configurable" do
      Application.put_env(:core, :ai_budget,
        daily_limit_cents: 500,
        monthly_limit_cents: 5_000,
        alert_pct: 0.1
      )

      # $1 of $5 = 20%, under the default 0.8 but over a configured 0.1.
      :ok = Budget.record_cost(:together, 10_000_000)

      assert :ok == Budget.check_budget(:together)
      assert_receive {:allowance_warning, _measurements, %{type: :daily}}
    end
  end

  describe "a charge the ledger could not record" do
    # ⛔ ALARMABLE, NOT ONLY LOGGED. `Spend.record/3` swallows a database fault
    # so a transient error does not kill a job that has already spent the money
    # — but the money is gone, so an under-counting ledger makes
    # `check_budget/1` permit calls it should refuse. A `Logger.error` alone is
    # indistinguishable from success to everything that watches.
    test "emits a counter when the write is dropped" do
      handler_id = "charge-dropped-#{inspect(make_ref())}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:stacks, :budget, :charge_dropped],
        fn _e, _m, meta, _c -> send(test_pid, {:charge_dropped, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok = Budget.record_cost(:together, 9_223_372_036_854_775_808)

      assert_receive {:charge_dropped, %{provider: "together"}},
                     1_000,
                     "a charge was dropped with no counter — the ledger is under-counting and " <>
                       "nothing can alarm on it"
    end

    test "a dropped charge is not counted in the recorded-cost series" do
      dropped_id = "cost-recorded-drop-#{inspect(make_ref())}"
      recorded_id = "cost-recorded-emit-#{inspect(make_ref())}"
      test_pid = self()

      :telemetry.attach(
        dropped_id,
        [:stacks, :budget, :charge_dropped],
        fn _e, _m, meta, _c -> send(test_pid, {:charge_dropped, meta}) end,
        nil
      )

      :telemetry.attach(
        recorded_id,
        [:stacks, :budget, :cost_recorded],
        fn _e, meas, _meta, _c -> send(test_pid, {:cost_recorded, meas}) end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach(dropped_id)
        :telemetry.detach(recorded_id)
      end)

      overflow = 9_223_372_036_854_775_808
      :ok = Budget.record_cost(:together, overflow)

      # The ledger refuses an over-int64 amount, so the charge alarms as a drop.
      assert_receive {:charge_dropped, %{provider: "together"}}, 1_000

      # It must NOT also land in `cost_recorded`: a cumulative sum a transparency
      # dashboard reports as spend cannot carry an amount the ledger never
      # recorded and could never hold. Matching the exact overflow keeps this
      # robust against a concurrent real charge — only the overflow path uses
      # this value, and after the fix it emits no recorded-cost event at all.
      refute_receive {:cost_recorded, %{amount_micro_cents: ^overflow}}, 200
    end

    # ⛔ THE LABEL IS BOUNDED, which is why this emit lives here and not in the
    # ledger. It was emitted from `Spend` on raw `to_string(provider)` while
    # every other `provider`-tagged budget series goes through
    # `bounded_provider/1` — a PUBLIC series with an unbounded label, against a
    # rule written down in the label gate's own justification for that tag.
    #
    # ⚖️ Arbitrary atoms genuinely reach this path: the upload telemetry and
    # pipeline suites pass `:telemetry_test`, `:monthly_test` and
    # `:test_provider`.
    test "an undeclared provider collapses to other rather than reaching the label" do
      handler_id = "charge-dropped-bound-#{inspect(make_ref())}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:stacks, :budget, :charge_dropped],
        fn _e, _m, meta, _c -> send(test_pid, {:charge_dropped, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok = Budget.record_cost(:a_provider_nobody_declared, 9_223_372_036_854_775_808)

      assert_receive {:charge_dropped, %{provider: provider}}, 1_000

      assert provider == "other",
             "an undeclared provider reached the label as #{inspect(provider)} — this is a " <>
               "public series and the tag is an unbounded cardinality commitment to the store"
    end

    # ⬛ ANTI-VACUITY: a successful charge must emit NO drop counter, or an
    # emitter that fired unconditionally would satisfy both cases above.
    test "a charge that lands emits no drop counter" do
      handler_id = "charge-dropped-none-#{inspect(make_ref())}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:stacks, :budget, :charge_dropped],
        fn _e, _m, meta, _c -> send(test_pid, {:charge_dropped, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok = Budget.record_cost(:together, 5_000)

      refute_receive {:charge_dropped, _}, 200
    end
  end
end
