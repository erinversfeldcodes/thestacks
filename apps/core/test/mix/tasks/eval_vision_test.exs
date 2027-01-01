defmodule Mix.Tasks.Eval.VisionTest do
  @moduledoc """
      The eval gate's own behaviour, which nothing tested until now.

      ⛔ THIS TASK IS A DEPLOY GATE AND HAD NO TEST. It decides whether a vision
      change ships, and the three verdicts it can reach — scored a regression,
      scored clean, could not score — were asserted by nobody. Two of them were
      wrong:

        * **"no baseline" exited 0.** A gate with nothing to compare against
          reported success, so every stack that had never recorded a baseline
          passed unconditionally and "nothing is being gated" read as "nothing
          is wrong".
        * **The baseline carried no model identity.** A new architecture would
          have inherited the VLM's number, so the first candidate for the vision
          redesign would have been gated against a baseline describing a
          different system — cleared or failed for a reason that had nothing to
          do with it.

      ⚖️ Asserted on the decision functions rather than by running the task:
      `run/1` calls a live vision service, and a test that needs the network to
      say whether a gate is correct is a test nobody runs on a PR.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Eval.Vision
  alias Stacks.AI.MockClient

  @identity %{model: "qwen2-vl-7b", modal_app: "https://vision.example.test", total: 6}

  # ⚠️ `"total" => 6` to match `@identity`, which these cases build by hand
  # and which therefore carries no corpus size. The baseline is keyed to the
  # corpus as well as the model now, so a literal 6 here would make every case
  # below raise "THE CORPUS CHANGED SIZE" — true, and not what they are about.
  defp recorded(attrs) do
    Jason.encode!(Map.merge(%{"passed" => 6, "total" => 6}, attrs))
  end

  describe "a baseline belongs to a model" do
    test "the same identity compares" do
      body = recorded(%{"model" => "qwen2-vl-7b", "modal_app" => "https://vision.example.test"})

      assert {:ok, 6} = Vision.baseline_for(body, @identity)
    end

    # ⛔ THE CASE THE VISION REDESIGN TURNS ON. A candidate architecture must not
    # be measured against the baseline of the model it replaces.
    test "a different model is a mismatch, not a comparison" do
      body =
        recorded(%{"model" => "some-other-vlm", "modal_app" => "https://vision.example.test"})

      assert {:mismatch, "some-other-vlm"} = Vision.baseline_for(body, @identity),
             "a baseline recorded for another model must not be borrowed — a new " <>
               "architecture earns its own"
    end

    # ⛔ REVERSED DELIBERATELY: the same model on a different deployment is
    # NOT a mismatch, and the previous rule here made the file unusable.
    #
    # The earlier reasoning — "the same weights behind a different app are not
    # self-evidently the same system" — is defensible in the abstract and was
    # wrong in this deployment topology. `MODAL_APP` is `thestacks-vision` in
    # production and an EPHEMERAL per-branch URL on a preview, so with the URL
    # in the key one file could describe only one environment: each `--record`
    # destroyed the other's, and whichever deployed next halted as a broken
    # gate. A real `just ci` run proved it, writing a preview URL into its
    # artefact that the same run's cleanup then deleted.
    #
    # ⚖️ So the score is keyed on the MODEL and the CORPUS, and the deployment
    # is kept in the file as provenance — printed when the gate refuses,
    # compared against nothing.
    test "the same model on a different deployment is comparable, not a mismatch" do
      body = recorded(%{"model" => "qwen2-vl-7b", "modal_app" => "https://other.example.test"})

      assert {:ok, 6} = Vision.baseline_for(body, @identity),
             "a baseline recorded on another deployment of the SAME model must still " <>
               "compare — keying on an ephemeral preview URL is what made this file " <>
               "unable to hold a true answer for prod and preview at once"
    end

    # ⬛ AND THE PROVENANCE IS STILL RECORDED, or dropping it from the key
    # would have quietly dropped it altogether — leaving no way to tell which
    # deployment produced a number that looks wrong.
    test "the deployment is still written to the file, as provenance" do
      identity = Vision.model_identity(6)

      assert Map.has_key?(identity, :modal_app),
             "the service URL must still be captured — it is not part of the comparison, " <>
               "but it is the only record of where a score came from"
    end

    # ⛔ THE COMMITTED BASELINE IS READ, not a fixture — because the thing this
    # case protects is a FILE, and a fixture asserting the same shape would stay
    # green while the real file was unusable. That is exactly what happened:
    # the committed baseline predated model-keying, so a full `just ci` scored
    # 8/8 against a live service and then refused, naming its own baseline as
    # the broken half.
    #
    # ⚖️ The identity here is deliberately a DIFFERENT deployment from the one
    # the file was recorded on. The recorded `modal_app` is an ephemeral preview
    # URL that the same CI run then deleted, so if the URL were still part of
    # the key this file could never support a production run — one file, two
    # environments, each `--record` destroying the other's.
    test "the committed baseline compares from a deployment that is not the one it was recorded on" do
      body = File.read!("priv/eval/vision_baseline.json")
      recorded = Jason.decode!(body)

      identity = %{
        model: recorded["model"],
        modal_app: "https://some-other-deployment.example.modal.run",
        total: recorded["total"]
      }

      assert {:ok, passed} = Vision.baseline_for(body, identity),
             "the committed baseline does not support a run from another deployment of the " <>
               "same model — a preview-recorded baseline must serve production, or the file " <>
               "can only ever describe one environment"

      assert passed == recorded["passed"]
    end

    # ⬛ ANTI-VACUITY: if `baseline_for/2` returned `{:mismatch, _}` for
    # everything, the two cases above would pass and the gate would never
    # compare anything again. The matching case above is what excludes that —
    # and this one excludes the opposite, a parser that accepts anything.
    test "a baseline with no model recorded at all is a mismatch" do
      body = recorded(%{})

      assert {:mismatch, nil} = Vision.baseline_for(body, @identity),
             "a baseline predating model identity cannot be assumed to describe this " <>
               "model — it is exactly the inheritance this change prevents"
    end

    test "an unparseable baseline is distinguishable from an absent one" do
      assert :unreadable = Vision.baseline_for("{not json", @identity),
             "a corrupt baseline file must not read as 'no baseline yet' — one is a " <>
               "setup state, the other is a fault"
    end
  end

  describe "the identity it scores under" do
    test "is read from the same config the service call uses" do
      identity = Vision.model_identity(6)

      assert Map.has_key?(identity, :model)
      assert Map.has_key?(identity, :modal_app)
    end
  end

  describe "identity matching reads answers, not catalogue typography" do
    # The first full cascade run failed FOUR correctly-resolved clear covers
    # on catalogue conventions. Each case below is one of those live
    # artifacts, verbatim.
    test "a comma-inverted catalogue title matches its cover form" do
      assert Vision.identity_ok?("The Year of Magical Thinking", [
               "Year of Magical Thinking, The"
             ])

      assert Vision.identity_ok?("A Child Is Born", ["Child Is Born, A"])
    end

    test "a collapsed hyphen compound still matches" do
      assert Vision.identity_ok?("The New Complete Book of Self-Sufficiency", [
               "The New Complete Book Of Selfsufficiency"
             ])
    end

    # ⬛ ANTI-VACUITY both ways: canonicalisation must not manufacture
    # matches. The live wrong-book case stays a mismatch — a SHORTER
    # same-prefix title cannot satisfy a LONGER expectation.
    test "a wrong-but-similar shorter title still fails" do
      refute Vision.identity_ok?("The Tibetan Book of the Dead", ["The Book of the Dead"])
    end

    test "an unrelated title still fails" do
      refute Vision.identity_ok?("The Year of Magical Thinking", ["Year of the Monkey"])
    end
  end

  describe "the 7B end-state reference is read-only" do
    # ⛔ The two-baseline protocol's teeth. `--record` after the model swap
    # writes the DROP-IN baseline; the 7B reference is the end-state bar, and
    # overwriting it would silently make the accepted 4B regression the
    # permanent reference. The guard sits in the WRITE path, below every
    # routing decision, so the env-var route is as refused as the flag route.
    test "a record aimed at the reference file is refused, whatever routed it there" do
      tmp_dir = Path.join(System.tmp_dir!(), "eval-ref-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      tmp = Path.join(tmp_dir, "vision_baseline_7b_reference.json")
      File.write!(tmp, ~s({"passed": 86, "total": 122, "model": "Qwen/Qwen2.5-VL-7B-Instruct"}))

      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm_rf(tmp_dir)
      end)

      results = [%{ok: true, name: "a", detail: ""}]

      error =
        assert_raise Mix.Error, fn ->
          Vision.gate(results, true)
        end

      assert error.message =~ "read-only by protocol",
             "expected the reference write refusal; got: #{error.message}"

      # ⬛ ANTI-VACUITY: the refusal left the file byte-identical.
      assert File.read!(tmp) =~ ~s("passed": 86)
    end

    test "--against-reference routes the comparison to the reference file" do
      # The routing half: gate/3 with against_reference? reads the app-dir
      # reference, NOT the env-var drop-in path — proven by planting an
      # impossible env baseline and watching it be ignored.
      System.put_env("EVAL_VISION_BASELINE_PATH", "/nonexistent/decoy.json")
      on_exit(fn -> System.delete_env("EVAL_VISION_BASELINE_PATH") end)

      results = [%{ok: true, name: "a", detail: ""}]

      # The committed reference is model-stamped Qwen2.5-VL-7B; the test env's
      # model identity differs, so the model-mismatch refusal fires — and a
      # refusal NAMING THE REFERENCE'S OWN MODEL is the proof of which file
      # was read (the decoy would have produced the absent-baseline branch).
      error =
        assert_raise Mix.Error, fn ->
          Vision.gate(results, false, true)
        end

      refute error.message =~ "decoy",
             "the decoy env path must be ignored under --against-reference"

      assert error.message =~ "Qwen/Qwen2.5-VL-7B-Instruct",
             "the refusal should name the reference's recorded model; got: " <>
               error.message
    end
  end

  describe "a gate with nothing to compare against" do
    setup do
      # A baseline path the task will not find, so `read_baseline` returns
      # `:absent` — the state every stack is in before the first `--record`.
      previous = Application.get_env(:core, :vision_model)

      Application.put_env(
        :core,
        :vision_model,
        "a-model-with-no-baseline-#{System.unique_integer()}"
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:core, :vision_model, previous),
          else: Application.delete_env(:core, :vision_model)
      end)

      :ok
    end

    # ⚠️ ASSERTS THE EXACT BRANCH, not "something raised". Written first with a
    # loose `NO BASELINE FOR THIS MODEL|NO BASELINE` alternation, it passed
    # against BOTH branches — so a probe restoring the `:absent` branch to
    # `Mix.shell().info` left it green, because this setup actually exercises
    # the MISMATCH path. A test that cannot say which refusal it got is
    # satisfied by the wrong one.
    # ⛔ AND IT BRINGS ITS OWN BASELINE. It used to read the committed file,
    # whose contents it did not control — so when that file turned out to
    # predate model keying, this test silently started exercising a different
    # branch than the one it is named for. A test whose subject depends on a
    # tracked artefact's current contents is a test that changes meaning when
    # someone edits that artefact.
    test "an unrecognised model fails rather than passing" do
      tmp =
        Path.join(System.tmp_dir!(), "eval-mismatch-#{System.unique_integer([:positive])}.json")

      File.write!(
        tmp,
        ~s({"total": null, "passed": 2, "model": "some-other-architecture", ) <>
          ~s("modal_app": "http://localhost:8000"})
      )

      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(tmp)
      end)

      results = [%{ok: true, name: "a", detail: ""}, %{ok: true, name: "b", detail: ""}]

      error =
        assert_raise Mix.Error, fn ->
          Vision.gate(results, false)
        end

      assert error.message =~ "NO BASELINE FOR THIS MODEL",
             "expected the model-mismatch refusal; got: #{error.message}"

      assert error.message =~ "some-other-architecture",
             "the refusal should name the model the baseline WAS recorded for, or the " <>
               "next person re-records blind"
    end

    # ⚠️ A LEGACY BASELINE IS ITS OWN BRANCH: a score with no `model`, from
    # before baselines were keyed. The generic mismatch message would read
    # "recorded for nil" and send whoever hits it looking for a model called nil.
    #
    # ⛔ DRIVEN THROUGH `baseline_for/2` ON A FIXTURE, not through `gate/2` on
    # the committed file — because it used to do the latter, and it was passing
    # only BECAUSE the real baseline was broken. Recording a valid one flipped
    # this case to the ordinary mismatch refusal, which is correct behaviour and
    # looked like a regression. A test that reads a real artefact to exercise a
    # defect branch dies the moment the artefact is fixed, and takes its branch's
    # coverage with it.
    test "a baseline that names no model says so, rather than naming nil" do
      legacy = ~s({"total": 6, "passed": 6, "recorded_at": "2026-08-20T10:08:09Z"})

      assert {:mismatch, nil} = Vision.baseline_for(legacy, @identity),
             "a baseline with no model must be distinguishable from one recorded for a " <>
               "different model — the refusal wording depends on telling them apart"
    end

    # ⛔ THE HOUSE FAILURE MODE, AND IT NEEDS THE FILE GONE TO REACH IT. This
    # branch used to print a note and exit 0 — a deploy gate reporting success
    # because it had nothing to compare against, so every stack that had never
    # recorded a baseline passed unconditionally.
    test "no baseline file at all fails too" do
      path = Path.join(Application.app_dir(:core), "priv/eval/vision_baseline.json")
      kept = File.read(path)
      File.rm(path)

      on_exit(fn ->
        case kept do
          {:ok, body} -> File.write!(path, body)
          _ -> :ok
        end
      end)

      error =
        assert_raise Mix.Error, fn ->
          Vision.gate([%{ok: true, name: "a", detail: ""}], false)
        end

      assert error.message =~ "NO BASELINE",
             "a gate with no baseline file must refuse; got: #{error.message}"
    end

    # ⚖️ ANTI-VACUITY: `--record` must still work, or the fix above would make
    # the baseline impossible to create and the gate permanently red.
    #
    # ⛔ AND IT RECORDS INTO A TEMP FILE, BECAUSE WITHOUT THAT IT OVERWRITES
    # THE COMMITTED BASELINE. `_build/<env>/lib/core/priv` is a SYMLINK to
    # `apps/core/priv`, so `Application.app_dir/1` under test does not reach a
    # build copy — it reaches the tracked file. One run of this test replaced
    # the real 6/6 baseline with `1/1` for a model called
    # `a-model-with-no-baseline--576460752303423033`, and only `git status`
    # caught it. A test that corrupts the artefact it is checking is worse
    # than a failing one.
    test "but recording one is still allowed" do
      tmp =
        Path.join(System.tmp_dir!(), "eval-baseline-#{System.unique_integer([:positive])}.json")

      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(tmp)
      end)

      results = [%{ok: true, name: "a", detail: ""}]

      assert Vision.gate(results, true) != :error

      assert File.exists?(tmp),
             "recording wrote nothing to the override path, so this test is not " <>
               "exercising the recording it claims to"
    end

    # ⬛ THE GUARD ON THE GUARD. If the override is ever dropped, recording goes
    # back to writing the committed file — so this asserts the tracked baseline
    # is untouched by a recording run, which is the property that actually
    # matters rather than the mechanism that provides it.
    test "recording does not touch the committed baseline" do
      committed = Path.join(Application.app_dir(:core), "priv/eval/vision_baseline.json")
      before = File.read(committed)

      tmp =
        Path.join(System.tmp_dir!(), "eval-baseline-#{System.unique_integer([:positive])}.json")

      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(tmp)
      end)

      Vision.gate([%{ok: true, name: "a", detail: ""}], true)

      assert File.read(committed) == before,
             "a recording run modified the committed baseline — the gate's own reference " <>
               "point, which outlives the test run"
    end
  end

  describe "the three outcomes it can reach" do
    # ⛔ ONLY ONE OF THE THREE IS EVIDENCE ABOUT THE MODEL. A wrong answer is;
    # a call that never completed is not; and a fixture the harness could not
    # read is a fact about the CORPUS. Collapsing the last two into "miss" is
    # how a moved file or a cold service gets reported as a model regression —
    # which this task did once, and the retry comment records.
    # ⛔ THIS TEST USED TO INVOKE NO PRODUCTION CODE AT ALL. It built a literal
    # and asserted facts about the literal — so it passed with
    # `lib/mix/tasks/eval.vision.ex` **deleted from the repository**, which is
    # how a reviewer found it. And it was this issue's DoD evidence for the
    # first of the three outcomes, so that row rested on nothing.
    #
    # ⚖️ Rewritten to drive `gate/2`, where the claim actually lives: a wrong
    # answer is SCORED, so it counts against the baseline and a regression is
    # reported. The distinction from an unscored case — which refuses the
    # verdict instead of failing it — is the whole point of the three outcomes,
    # and only a run can show it.
    test "a wrong answer is scored, and counts against the baseline" do
      tmp = Path.join(System.tmp_dir!(), "eval-wrong-#{System.unique_integer([:positive])}.json")
      # ⚖️ The identity is built with the SAME size this case scores — two
      # results — so the corpus-changed arm cannot fire and the case tests the
      # REGRESSION arm it is named for. Writing a mismatched total made it raise
      # "THE CORPUS CHANGED SIZE": a true refusal, for the wrong reason, with
      # the assertion still reading "REGRESSION".
      identity = Vision.model_identity(2)

      File.write!(
        tmp,
        Jason.encode!(%{
          total: Map.get(identity, :total),
          passed: 2,
          model: identity.model,
          modal_app: identity.modal_app
        })
      )

      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(tmp)
      end)

      results = [
        %{ok: true, name: "a", detail: ""},
        %{ok: false, name: "b", detail: "is_book=false"}
      ]

      error = assert_raise Mix.Error, fn -> Vision.gate(results, false) end

      assert error.message =~ "REGRESSION",
             "a wrong answer must count against the baseline; got: #{error.message}"

      assert error.message =~ "1/2",
             "the refusal should carry the score it reached"
    end

    # ⚠️ Drives `gate/2` rather than asserting a map shape: the claim is that an
    # unscored case STOPS the gate, not merely that it carries a flag.
    test "an unscored case refuses the verdict instead of failing it" do
      results = [
        %{ok: true, name: "a", detail: ""},
        %{ok: false, name: "b", unscored: true, detail: "call failed"}
      ]

      error = assert_raise Mix.Error, fn -> Vision.gate(results, false) end

      assert error.message =~ "INCOMPLETE",
             "an unscored case must neither prove a regression nor clear the gate; got: " <>
               error.message

      refute error.message =~ "REGRESSION",
             "a case that could not be scored must not be reported as the model getting " <>
               "something wrong — that is the misattribution this class exists to prevent"
    end

    # ⛔ THE CORPUS'S OWN DECAY, which used to read as the model regressing. A
    # fixture that was moved, renamed or never committed scored `ok: false` with
    # no `unscored` flag — so a missing file counted against the baseline and
    # the next person would have gone looking at the model.
    test "a fixture the harness cannot read is unscored, not a miss" do
      scored =
        Vision.score_image(%{
          path: "no/such/fixture-#{System.unique_integer([:positive])}.jpg",
          name: "missing",
          expect_book: true,
          expect_isbn: nil
        })

      assert scored.unscored,
             "an unreadable fixture is a fact about the corpus, not an answer from the " <>
               "model — scoring it as a miss makes corpus decay look like regression"

      assert scored.detail =~ "the corpus, not the model"
    end

    # ⚖️ ANTI-VACUITY: without this, a `gate/2` that raised INCOMPLETE on
    # everything would pass the case above.
    test "a fully scored run reaches a verdict" do
      results = [%{ok: true, name: "a", detail: ""}]

      error = assert_raise Mix.Error, fn -> Vision.gate(results, false) end

      refute error.message =~ "INCOMPLETE",
             "a run with nothing unscored must reach a baseline verdict, not refuse one"
    end
  end

  describe "what a run leaves behind" do
    setup do
      path = Path.join(System.tmp_dir!(), "eval-run-#{System.unique_integer([:positive])}.json")
      System.put_env("EVAL_VISION_RESULT_PATH", path)

      # ⛔ THE BASELINE PATH TOO, OR A PASSING TEST REWRITES A TRACKED FILE.
      # This setup redirected only the RUN artefact, and every test here passed
      # `false` to `gate/2` — a failing run raises before recording a baseline,
      # so the gap never showed. The first test to pass `true` overwrote
      # apps/core/priv/eval/vision_baseline.json, replacing a real 8/8 record of
      # the deployed model with a two-case fixture's 2/2.
      #
      # ⚠️ That file is the gate's comparison point: a corrupted baseline makes
      # the next real eval either refuse against a fiction or pass against one.
      # Redirected in the setup rather than per-test, because the next person to
      # write a passing case here would hit exactly the same trap.
      baseline =
        Path.join(System.tmp_dir!(), "eval-baseline-#{System.unique_integer([:positive])}.json")

      System.put_env("EVAL_VISION_BASELINE_PATH", baseline)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_RESULT_PATH")
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(path)
        File.rm(baseline)
      end)

      {:ok, path: path}
    end

    # ⛔ WRITTEN EVEN WHEN THE GATE REFUSES, which is the whole point. Every
    # verdict branch can raise, so an artefact written after the decision would
    # exist only for runs that passed — and the runs worth reading later are the
    # ones that did not.
    test "a failing run still records what happened", %{path: path} do
      results = [
        %{ok: true, name: "a", stratum: :clean_barcode, detail: ""},
        %{ok: false, name: "b", stratum: :hostile_orientation, detail: "is_book=false"}
      ]

      assert_raise Mix.Error, fn -> Vision.gate(results, false) end

      assert File.exists?(path),
             "the run raised and left no record — a gate that records only its successes " <>
               "has no history"

      recorded = path |> File.read!() |> Jason.decode!()
      assert recorded["passed"] == 1
      assert recorded["total"] == 2
      assert length(recorded["cases"]) == 2
    end

    # ⛔ THE MEASUREMENTS, WHICH WERE CAPTURED AND DROPPED FOR AS LONG AS THEY
    # EXISTED. `tier`, `timings_ms`, `gpu_cold` and `wall_ms` were all read off
    # each response and none reached the artefact — the `gpu_cold` line even
    # carried a comment about fixing a silent-nil bug in a value nothing
    # consumed. A probe that deleted all four from the payload left 39 tests
    # green, because the only assertion was `length(cases) == 2`.
    #
    # ⚖️ This matters beyond tidiness: these artefacts are the measurement
    # substrate a cost-and-latency decomposition is computed from. PromEx
    # counters live in one node's memory and a preview wipes them every deploy,
    # so these files are the only samples that outlive the process that produced
    # them. A dropped field is a figure the ADR cannot be argued from.
    test "the artefact records what each case COST, not just whether it passed", %{path: path} do
      results = [
        %{
          ok: true,
          name: "a",
          stratum: :clean_barcode,
          detail: "",
          tier: "ANALYSIS_TIER_BARCODE",
          timings_ms: %{"barcode" => 7},
          gpu_cold: false,
          wall_ms: 120
        },
        %{
          ok: true,
          name: "b",
          stratum: :hostile_orientation,
          detail: "",
          tier: "ANALYSIS_TIER_VLM_EXTRACT",
          timings_ms: %{"classify" => 20_500, "extract" => 12_400},
          gpu_cold: true,
          wall_ms: 33_000
        }
      ]

      Vision.gate(results, true)
      recorded = path |> File.read!() |> Jason.decode!()
      [barcode, vlm] = recorded["cases"]

      assert barcode["tier"] == "ANALYSIS_TIER_BARCODE"
      assert barcode["gpu_cold"] == false
      assert barcode["wall_ms"] == 120

      assert vlm["tier"] == "ANALYSIS_TIER_VLM_EXTRACT",
             "without the tier the decomposition cannot separate the GPU path from the barcode " <>
               "pre-pass, which is the whole shape of the cost"

      assert vlm["gpu_cold"] == true,
             "the cold flag is what prices the 300s idle tail — ~90% of an identification's cost"

      assert vlm["timings_ms"] == %{"classify" => 20_500, "extract" => 12_400},
             "per-stage timings are what a p95 is taken over"

      assert vlm["wall_ms"] == 33_000
    end

    test "and carries the per-stratum breakdown", %{path: path} do
      results = [
        %{ok: true, name: "a", stratum: :clean_barcode, detail: ""},
        %{ok: false, name: "b", stratum: :clean_barcode, detail: ""},
        %{ok: true, name: "c", stratum: :negative, detail: ""}
      ]

      assert_raise Mix.Error, fn -> Vision.gate(results, false) end

      recorded = path |> File.read!() |> Jason.decode!()

      assert recorded["per_stratum"]["clean_barcode"] == %{
               "passed" => 1,
               "scored" => 2,
               "unscored" => 0
             }

      assert recorded["per_stratum"]["negative"]["passed"] == 1
    end
  end

  describe "scores by stratum" do
    # ⚠️ `scored` EXCLUDES the unscored, so a stratum whose fixtures all went
    # missing reads 0/0 beside its unscored count — not 0/3, which would be
    # indistinguishable from a model getting every one wrong. That is the same
    # misattribution the unscored class exists to prevent, one aggregation up.
    test "an unscored case is not counted as a failure in its stratum" do
      results = [
        %{ok: true, name: "a", stratum: :clean_barcode, detail: ""},
        %{ok: false, name: "b", stratum: :clean_barcode, unscored: true, detail: ""}
      ]

      assert [{:clean_barcode, counts}] = Vision.per_stratum(results)
      assert counts == %{passed: 1, scored: 1, unscored: 1}
    end

    test "a stratum whose fixtures all vanished reads 0/0, not 0/n" do
      results = [
        %{ok: false, name: "a", stratum: :negative, unscored: true, detail: ""},
        %{ok: false, name: "b", stratum: :negative, unscored: true, detail: ""}
      ]

      assert [{:negative, %{passed: 0, scored: 0, unscored: 2}}] = Vision.per_stratum(results)
    end
  end

  describe "the corpus manifest" do
    # ⛔ THE FIELDS THAT CANNOT BE DERIVED FROM THE IMAGE. `provenance` is the
    # evidence that the no-user-images rule was kept — the one rule in this
    # corpus that is absolute — and `notes` is why the item is in the set at
    # all. An item nobody can justify is an item nobody will dare delete when it
    # becomes wrong.
    #
    # ⚠️ Guarded here rather than trusted, because the failure mode is adding a
    # fixture in a hurry: the corpus still scores, the gate still passes, and
    # the provenance of one image is simply absent. By the time anyone asks, the
    # person who took it may not remember.
    @corpus_fields [:name, :path, :stratum, :expect_book, :provenance, :notes]

    setup do
      path = Path.join(Application.app_dir(:core), "priv/eval/vision_corpus.exs")
      {corpus, _} = Code.eval_file(path)

      # ⛔ NON-EMPTINESS LIVES HERE, NOT IN ONE TEST. It used to be an
      # `assert length(corpus) >= 8` inside the field-coverage case — so with
      # the corpus emptied to `[]`, that case reddened and **two siblings stayed
      # green**: the provenance guard (the one defending the no-user-images
      # rule) and the label-agreement one. Both are bare `for item <- corpus`
      # loops, vacuous over nothing. The anti-vacuity check was in the test that
      # needed it least. Measured again after hoisting: an empty corpus now reds
      # every case in this block.
      #
      # ⚖️ And it is ONLY non-emptiness. The size floor is a separate named
      # assertion below, because conflating the two means the first legitimate
      # fixture deletion reds a test whose message says "the corpus shrank" —
      # literally correct, and cheapest to resolve by lowering the number.
      refute corpus == [], "the corpus is empty, so every case in this block is vacuous"
      {:ok, corpus: corpus}
    end

    test "every item carries the corpus plan's section-3 fields", %{corpus: corpus} do
      for item <- corpus, field <- @corpus_fields do
        assert Map.has_key?(item, field),
               "#{inspect(Map.get(item, :name, item))} is missing #{inspect(field)}"
      end
    end

    # ⚖️ THE SIZE FLOOR, NAMED SEPARATELY from the non-emptiness guard in
    # `setup`. This is the one that gets edited rather than investigated: a
    # legitimate fixture deletion reds it, and the cheapest resolution is to
    # lower the number. Keeping it distinct means nobody can satisfy
    # anti-vacuity by doing that.
    test "the corpus has not shrunk below what rejection scoring needs", %{corpus: corpus} do
      assert length(corpus) >= 8,
             "the corpus holds #{length(corpus)} fixtures; eight is what makes three " <>
               "negatives a meaningful fraction of it"
    end

    test "provenance records who took the photograph and when", %{corpus: corpus} do
      for item <- corpus do
        assert %{photographer: who, captured: when_, source: source} = item.provenance
        assert is_binary(who) and who != ""
        assert is_binary(when_) and when_ != ""

        # ⚖️ :social_media is an OWNER-APPROVED exception to the owned/synthetic
        # rule — a restricted-beta corpus of public-profile book screenshots,
        # included under fair use with a post-merge consent/removal plan. The
        # DOCUMENTED corpus-rule prose is deliberately left unchanged pending
        # that decision; these entries carry source: :social_media so they stay
        # findable and removable.
        assert source in [:owned, :synthetic, :social_media],
               "#{item.name} claims source #{inspect(source)} — allowed sources are " <>
                 "owned, synthetic, or the restricted-beta :social_media exception"
      end
    end

    # ⛔ REJECTION ACCURACY WAS UNSCORABLE, AND THAT IS WHAT THESE NEGATIVES ARE
    # FOR.
    #
    # With one negative out of six fixtures, a model answering "yes, a book" to
    # every image scores 5/6 — which reads as a good model and is a measurement
    # of nothing. The number of negatives IS the resolution of the rejection
    # score, so it is asserted rather than left to whoever adds the next
    # fixture.
    #
    # ⚠️ Three is still coarse. It is enough to tell a model that rejects from
    # one that never does, which is the distinction the corpus could not make
    # at all before, and not enough to rank two models that both reject
    # sometimes.
    test "there are enough negatives for rejection accuracy to mean something",
         %{corpus: corpus} do
      # ⚖️ DERIVED, not declared. `expect_rejection` was a second field that had
      # to agree with `expect_book` — and a test enforcing agreement between two
      # fields is the expensive substitute for having one. Nothing in `lib/`,
      # `scripts/` or the workflows ever read it.
      negatives = Enum.reject(corpus, & &1.expect_book)

      assert length(negatives) >= 3,
             "only #{length(negatives)} negative(s): a model answering \"yes, a book\" " <>
               "to everything would score " <>
               "#{length(corpus) - length(negatives)}/#{length(corpus)}, which is not a " <>
               "measurement of rejection"

      # ⬛ And they must be DIFFERENT KINDS of negative, or three copies of one
      # image would satisfy the count while testing one failure mode.
      assert length(Enum.uniq_by(negatives, & &1.path)) == length(negatives),
             "two negatives point at the same image"
    end
  end

  describe "identity alternates" do
    # An expect_titles entry may list edition/catalogue alternates (e.g.
    # "Idioten" for Batuman's "The Idiot"); any one matching is a match, and
    # none matching is a miss.
    test "a list entry matches when any alternate matches" do
      assert Vision.identity_ok?(["The Idiot", "Idioten"], ["Idioten"])
      assert Vision.identity_ok?(["The Idiot", "Idioten"], ["The Idiot: A Novel"])
      refute Vision.identity_ok?(["The Idiot", "Idioten"], ["Either/Or"])
    end
  end

  describe "E2E upload fixtures are eval-gated" do
    # The live-upload E2E (upload.spec.ts) drives real images through the
    # deployed pipeline; when one is not recognisable the spec fails after a
    # full preview deploy — the most expensive place to learn it. The eval is
    # the cheap upstream gate, so EVERY image that spec uploads must be a
    # corpus entry; the vision-eval job then proves recognisability per push.
    # This test enforces only the MEMBERSHIP — the recognising is the live
    # eval's job, not a unit test's.
    test "every image upload.spec.ts uploads has a corpus entry" do
      spec_path =
        Path.join([__DIR__, "..", "..", "..", "..", "..", "e2e", "tests", "upload.spec.ts"])
        |> Path.expand()

      spec = File.read!(spec_path)

      fixtures =
        ~r{images/([\w.-]+\.(?:jpe?g|png))}i
        |> Regex.scan(spec)
        |> Enum.map(fn [_, file] -> String.downcase(file) end)
        |> Enum.uniq()

      assert fixtures != [], "no image uploads found in #{spec_path} — the regex went stale"

      corpus_path = Path.join(Application.app_dir(:core), "priv/eval/vision_corpus.exs")
      {corpus, _} = Code.eval_file(corpus_path)
      corpus_files = MapSet.new(corpus, &String.downcase(Path.basename(&1.path)))

      missing = Enum.reject(fixtures, &MapSet.member?(corpus_files, &1))

      assert missing == [],
             "upload.spec.ts uploads image(s) with NO eval-corpus entry — the eval is " <>
               "the recognisability pre-gate, so add them to vision_corpus.exs first: " <>
               inspect(missing)
    end
  end

  describe "running one stratum" do
    setup do
      path = Path.join(Application.app_dir(:core), "priv/eval/vision_corpus.exs")
      {corpus, _} = Code.eval_file(path)
      {:ok, corpus: corpus}
    end

    test "selects only that stratum", %{corpus: corpus} do
      filtered = Vision.only_stratum(corpus, "clean_barcode")

      assert filtered != []
      assert Enum.all?(filtered, &(&1.stratum == :clean_barcode))
      assert length(filtered) < length(corpus), "the filter selected everything"
    end

    test "no filter means the whole corpus", %{corpus: corpus} do
      assert Vision.only_stratum(corpus, nil) == corpus
    end

    # ⛔ THE CASE THAT STOPS A TYPO BECOMING A PASSING GATE. A misspelled
    # stratum selects nothing; a run over nothing scores 0/0 and reports no
    # regression — a gate passing because it tested nothing, which is the exact
    # shape of the "no baseline exits 0" defect one argument along.
    test "a stratum nobody has refuses rather than scoring nothing", %{corpus: corpus} do
      error = assert_raise Mix.Error, fn -> Vision.only_stratum(corpus, "clean_barcodes") end

      assert error.message =~ "no corpus item has stratum",
             "a misspelled stratum must refuse; got: #{error.message}"

      assert error.message =~ "clean_barcode",
             "the refusal should name the strata that DO exist, or the next person " <>
               "guesses twice"
    end
  end

  describe "a baseline recorded before baselines named their model" do
    # ⛔ THE COMMITTED BASELINE IS ONE OF THESE, AND THIS CHANGE MAKES THE
    # DEPLOY GATE FAIL ON IT.
    #
    # `priv/eval/vision_baseline.json` carries `{"total": 6, "passed": 6,
    # "recorded_at": …}` and no `model`, because it was recorded before scores
    # were keyed by the model they describe. That is the right outcome — a
    # score with no model cannot support a no-regression claim for any model —
    # but the generic mismatch message would read "recorded for nil" and send
    # whoever hits it looking for a model called nil.
    #
    # ⚠️ PR CI never runs this path; only a deploy does. So the message is the
    # whole of the help available at the moment it fires.
    test "it says the baseline names no model, not that the model is nil" do
      identity = %{model: "Qwen/Qwen2.5-VL-7B-Instruct", modal_app: "https://example.test"}
      legacy = ~s({"total": 6, "passed": 6, "recorded_at": "2026-08-20T10:08:09Z"})

      assert {:mismatch, nil} = Vision.baseline_for(legacy, identity)
    end

    test "a baseline naming a DIFFERENT model is a different case" do
      identity = %{model: "new-architecture", modal_app: "https://example.test"}

      recorded =
        ~s({"total": null, "passed": 6, "model": "Qwen/Qwen2.5-VL-7B-Instruct", ) <>
          ~s("modal_app": "https://example.test"})

      assert {:mismatch, "Qwen/Qwen2.5-VL-7B-Instruct"} = Vision.baseline_for(recorded, identity)
    end

    # ⬛ ANTI-VACUITY: a baseline that DOES match must still be accepted, or the
    # two cases above would be satisfied by a function that mismatched always.
    test "a matching baseline is accepted" do
      identity = %{model: "m", modal_app: "https://example.test"}

      recorded =
        ~s({"total": null, "passed": 6, "model": "m", "modal_app": "https://example.test"})

      assert {:ok, 6} = Vision.baseline_for(recorded, identity)
    end
  end

  describe "what the baseline is keyed to" do
    # ⛔ THE IDENTITY WAS A CONSTANT, SO THE BASELINE WAS STILL INHERITED.
    #
    # `model_identity/0` read `:core, :vision_model` — set **nowhere in this
    # repository**, only by a test. Every real run therefore scored as
    # `"unknown"`, and the gate printed it: "no regression (baseline 6 for
    # unknown)". The only varying component was the service URL, and a redesign
    # deploys to the same Modal app, so a new architecture would have inherited
    # the previous model's number. The requirement this keying exists for was
    # true in the suite and false in every environment.
    #
    # ⚖️ `/analyze` returns `model_used` and `Stacks.Moderation` already reads
    # it. It was on the very response the eval parsed and discarded.
    test "a model the service named beats the config default" do
      Application.put_env(:core, :vision_model, "from-config")
      on_exit(fn -> Application.delete_env(:core, :vision_model) end)

      assert Vision.model_identity(6).model == "from-config"

      # What a scored image leaves behind.
      Process.put({Vision, :model_used}, "what-the-service-said")

      assert Vision.model_identity(6).model == "what-the-service-said",
             "the config value won over the service's own answer — which is how a " <>
               "redesign inherits the previous model's baseline"
    end

    # ⬛ THE CONCURRENCY FIX. `score_image` runs in a `Task.async_stream` worker
    # at concurrency > 1, so the `Process.put` above lands in the worker,
    # invisible to the main process that builds the identity — every concurrent
    # run keyed its baseline on "unknown". The model each result carries crosses
    # that boundary, and the identity reads it ahead of the process dictionary.
    test "a model named on the results beats the process dictionary and config" do
      Application.put_env(:core, :vision_model, "from-config")
      Process.put({Vision, :model_used}, "from-process-dict")

      on_exit(fn ->
        Application.delete_env(:core, :vision_model)
        Process.delete({Vision, :model_used})
      end)

      # Several tiers answer a run — the VLM plus the CPU barcode/OCR pre-passes,
      # each naming itself. The identity is the DOMINANT model (the VLM), not
      # whichever tier happened to answer the first image ("local_ocr" here).
      results = [
        %{model_used: nil},
        %{model_used: "local_ocr"},
        %{model_used: "the-vlm"},
        %{model_used: "the-vlm"}
      ]

      assert Vision.model_identity(6, results).model == "the-vlm"
    end

    # ⬛ AND `"unknown"` IS STILL REACHABLE, deliberately: `model_identity/0` is
    # called before any image has been scored (by `--record` and by this suite),
    # so the fallback has to exist. What changed is that it is no longer the
    # ONLY value a real run can produce.
    test "with nothing scored and nothing configured it is unknown" do
      Process.delete({Vision, :model_used})
      Application.delete_env(:core, :vision_model)

      assert Vision.model_identity(6).model == "unknown"
    end
  end

  describe "the record an INCOMPLETE run leaves" do
    # ⛔ IT LEFT NONE, AND THAT IS THE RUN MOST WORTH LOOKING AT LATER.
    #
    # `write_run_artefact/5` sat BELOW the unscored check's `Mix.raise`, so
    # "written before the verdict" was true of every baseline branch and false
    # of the one outcome a cold Modal service actually produces. A gate that
    # records every failure except the transport ones has no history of the
    # thing that goes wrong most.
    test "an unscored run still writes its artefact" do
      tmp = Path.join(System.tmp_dir!(), "eval-run-#{System.unique_integer([:positive])}.json")
      System.put_env("EVAL_VISION_RESULT_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_RESULT_PATH")
        File.rm(tmp)
      end)

      results = [
        %{ok: true, name: "a", detail: ""},
        %{ok: false, name: "b", detail: "call failed", unscored: true}
      ]

      error = assert_raise Mix.Error, fn -> Vision.gate(results, false) end

      assert error.message =~ "INCOMPLETE"

      assert File.exists?(tmp),
             "the INCOMPLETE run left no artefact — the outcome a cold service produces " <>
               "is the one with no record"

      assert {:ok, %{"unscored" => 1}} = tmp |> File.read!() |> Jason.decode()
    end
  end

  describe "the baseline is keyed to the corpus, not just the model" do
    # ⛔ `total` WAS WRITTEN AND NEVER READ, so a 6/6 baseline cleared an
    # 8-fixture run scoring 6 — **both negatives this branch added could fail
    # and the gate would report no regression.** The reviewer's probe printed
    # exactly that: `score: 6/8` → `no regression (baseline 6 for unknown)`.
    #
    # ⚖️ A changed corpus is its own refusal rather than a regression: the old
    # number cannot be compared to the new one in either direction, so claiming
    # "regressed" would be a claim the data does not support.
    test "a baseline over a smaller corpus is refused, not compared" do
      identity = %{model: "m", modal_app: "https://example.test", total: 8}

      body = Jason.encode!(%{passed: 6, total: 6, model: "m", modal_app: "https://example.test"})

      assert {:different_corpus, 6} = Vision.baseline_for(body, identity)
    end

    # ⬛ ANTI-VACUITY: the SAME corpus size must still compare, or the case
    # above would be satisfied by a function that refused every baseline.
    test "the same corpus size compares" do
      identity = %{model: "m", modal_app: "https://example.test", total: 8}

      body = Jason.encode!(%{passed: 6, total: 8, model: "m", modal_app: "https://example.test"})

      assert {:ok, 6} = Vision.baseline_for(body, identity)
    end

    # ⛔ THE REGRESSION THIS GATE MISSED, IN THE NUMBERS IT MISSED IT WITH.
    # A prompt change moved the total from 57 to 67 while `clear_cover` fell
    # from 20/22 to 2/22 — the model stopped returning titles at all. The gate
    # compared totals only, so a rising number reported "no regression" over a
    # stratum that had collapsed by 18 points.
    test "a stratum that fell is a regression even though the total rose" do
      identity = %{
        model: "m",
        modal_app: "https://example.test",
        total: 44,
        strata: %{
          "clear_cover" => %{passed: 2, total: 22},
          "hostile_barcode" => %{passed: 20, total: 22}
        }
      }

      body =
        Jason.encode!(%{
          passed: 23,
          total: 44,
          model: "m",
          modal_app: "https://example.test",
          strata: %{
            "clear_cover" => %{passed: 20, total: 22},
            "hostile_barcode" => %{passed: 3, total: 22}
          }
        })

      assert {:slice_regression, dropped} = Vision.baseline_for(body, identity),
             "the total rose 23 -> 22... and a slice fell 20 -> 2. Comparing totals " <>
               "cannot see that, which is how an 18-point collapse shipped reported as " <>
               "an improvement"

      assert [{"clear_cover", 20, 2, 22}] == dropped,
             "the failing slice must be named with its before and after, or the gate " <>
               "tells someone to go looking — got #{inspect(dropped)}"
    end

    # ⬛ ANTI-VACUITY: a slice that IMPROVED must not trip it, or the gate
    # would refuse every run and be removed within a week.
    test "a stratum that rose is not a regression" do
      identity = %{
        model: "m",
        modal_app: "https://example.test",
        total: 22,
        strata: %{"hostile_barcode" => %{passed: 9, total: 22}}
      }

      body =
        Jason.encode!(%{
          passed: 3,
          total: 22,
          model: "m",
          modal_app: "https://example.test",
          strata: %{"hostile_barcode" => %{passed: 3, total: 22}}
        })

      assert {:ok, 3} = Vision.baseline_for(body, identity)
    end

    # ⚠️ A stratum the baseline never scored is NEW INFORMATION, not a
    # regression. Treating an absent slice as 0 would make every corpus growth
    # trip the gate — the mirror of the bug being guarded.
    test "a stratum the baseline never had does not trip the gate" do
      identity = %{
        model: "m",
        modal_app: "https://example.test",
        total: 30,
        strata: %{
          "clear_cover" => %{passed: 20, total: 22},
          "typography" => %{passed: 1, total: 8}
        }
      }

      body =
        Jason.encode!(%{
          passed: 20,
          total: 30,
          model: "m",
          modal_app: "https://example.test",
          strata: %{"clear_cover" => %{passed: 20, total: 22}}
        })

      assert {:ok, 20} = Vision.baseline_for(body, identity)
    end

    # ⛔ THE MIGRATION CASE, AND EVERY BASELINE ON DISK IS IN IT. Per-stratum
    # counts were added after baselines already existed, so the first run
    # against any of them reads a file with no `strata` key at all. If that
    # path raised, the gate would be broken for every caller on the day it
    # shipped — and the deploy script's E2E gate would report it as a model
    # regression, which is the wrong diagnosis entirely.
    test "a baseline recorded before strata existed still compares on the total" do
      identity = %{
        model: "m",
        modal_app: "https://example.test",
        total: 8,
        strata: %{"clear_cover" => %{passed: 2, total: 8}}
      }

      body = Jason.encode!(%{passed: 6, total: 8, model: "m", modal_app: "https://example.test"})

      assert {:ok, 6} = Vision.baseline_for(body, identity),
             "a legacy baseline has nothing to compare slices against, so the total is " <>
               "the only verdict available — and it must still be reached"
    end

    # ⚠️ And the model mismatch still wins, because it is the more fundamental
    # disagreement: a different model's number is not comparable whatever the
    # corpus did.
    test "a different model is reported as such even when the corpus also changed" do
      identity = %{model: "new", modal_app: "https://example.test", total: 8}

      body =
        Jason.encode!(%{passed: 6, total: 6, model: "old", modal_app: "https://example.test"})

      assert {:mismatch, "old"} = Vision.baseline_for(body, identity)
    end
  end

  describe "how wide the eval runs" do
    # ⚖️ The default is the baseline: every recorded run before this knob
    # existed was serial, so an unset environment must stay serial or the
    # latency columns of old and new artefacts silently stop being comparable.
    test "unset means serial" do
      System.delete_env("EVAL_VISION_CONCURRENCY")
      assert Vision.eval_concurrency() == 1
    end

    test "a caller can opt in, bounded by the sidecar's own container cap" do
      System.put_env("EVAL_VISION_CONCURRENCY", "6")
      assert Vision.eval_concurrency() == 6

      # max_containers=10 in the sidecar; driving wider than the fleet can
      # serve converts concurrency into queueing and queueing into timeouts.
      System.put_env("EVAL_VISION_CONCURRENCY", "64")
      assert Vision.eval_concurrency() == 10
    after
      System.delete_env("EVAL_VISION_CONCURRENCY")
    end

    # ⬛ ANTI-VACUITY for the default test: garbage must not crash the task at
    # its first line nor smuggle in surprise parallelism.
    test "garbage reads as serial" do
      for bad <- ["six", "", "0", "-3", "3x"] do
        System.put_env("EVAL_VISION_CONCURRENCY", bad)
        assert Vision.eval_concurrency() == 1, "#{inspect(bad)} must mean serial"
      end
    after
      System.delete_env("EVAL_VISION_CONCURRENCY")
    end
  end

  describe "a baseline written the way the task writes one" do
    # ⛔ MY FIXTURES AGREED WITH A FILE THE TASK CANNOT PRODUCE.
    #
    # The corpus size used to reach `model_identity/0` through the process
    # dictionary, set once at corpus selection — so a direct `gate/2` call left
    # it `nil`, while a baseline written by `write_baseline/4` always carries a
    # number. I then wrote `"total" => nil` into every fixture to stop the
    # cases tripping "THE CORPUS CHANGED SIZE", which made the suite agree with
    # a shape nothing emits. Measured at the time: a real artefact against a
    # direct identity gave `{:different_corpus, 6}` where the hand-written
    # fixture gave `{:ok, 6}`.
    #
    # ⚖️ This case closes that gap by round-tripping the task's OWN writer into
    # its own reader, so no hand-written shape can stand in for the real one.
    test "the task's own writer produces a baseline its own reader accepts" do
      tmp = Path.join(System.tmp_dir!(), "eval-rt-#{System.unique_integer([:positive])}.json")
      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(tmp)
      end)

      results = [
        %{ok: true, name: "a", detail: ""},
        %{ok: true, name: "b", detail: ""}
      ]

      # Record, then read back with the identity the same run would compute.
      Vision.gate(results, true)

      assert {:ok, 2} = Vision.baseline_for(File.read!(tmp), Vision.model_identity(2)),
             "the baseline this task wrote is not one it will accept — the writer and " <>
               "the reader disagree about a field, which a hand-written fixture cannot show"
    end

    # ⬛ AND A GENUINELY DIFFERENT CORPUS IS STILL REFUSED, so the case above
    # cannot pass by the comparison having been dropped.
    test "the same baseline is refused once the corpus has changed size" do
      tmp = Path.join(System.tmp_dir!(), "eval-rt2-#{System.unique_integer([:positive])}.json")
      System.put_env("EVAL_VISION_BASELINE_PATH", tmp)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(tmp)
      end)

      Vision.gate([%{ok: true, name: "a", detail: ""}], true)

      assert {:different_corpus, 1} =
               Vision.baseline_for(File.read!(tmp), Vision.model_identity(8))
    end
  end

  # ⛔ IDENTITY SCORING, and why the corpus needed it. 7 of the 8 original
  # fixtures carry `expect_isbn: nil`, and `isbn_ok` is
  # `is_nil(expect_isbn) or ...` — so the identity half of their score could
  # not fail, whatever the model answered. recall@1 was therefore uncomputable
  # on this corpus at any size, because growing it the same way adds more
  # fixtures with no identity to check.
  #
  # ⚖️ These tests drive `score_image/1` — the real scoring path, with the real
  # matcher — rather than restating the matching rule. A reimplemented rule
  # agrees with the real one exactly where both are right and diverges in
  # silence everywhere else.
  describe "scoring which book it is, not just that it is one" do
    setup do
      # ⚠️ `score_image/1` resolves `path` against the CORPUS ROOT (the umbrella
      # directory holding `images/`), so a fixture in the system temp dir reads
      # as `:enoent` and scores `unscored` — which is the harness being right
      # about corpus decay, not a test failure. The probe must therefore write
      # inside the real corpus directory and clean up after itself.
      root =
        Enum.reduce_while(0..6, File.cwd!(), fn _, dir ->
          if File.dir?(Path.join(dir, "images")),
            do: {:halt, dir},
            else: {:cont, Path.expand("..", dir)}
        end)

      name = "ident-probe-#{System.unique_integer([:positive])}.jpg"
      File.write!(Path.join([root, "images", name]), "not-a-real-jpeg-but-readable")
      on_exit(fn -> File.rm(Path.join([root, "images", name])) end)
      {:ok, fixture: Path.join("images", name)}
    end

    defp analyze_returning(title, author) do
      MockClient.put_response("analyze", fn _payload ->
        {:ok,
         %{
           "classification" => "CLASSIFICATION_RESULT_BOOK",
           "confidence" => 0.9,
           "model_used" => "mock",
           "books" => [
             %{
               "title" => title,
               "author" => author,
               "potential_isbns" => [],
               "raw_text" => nil,
               "confidence" => 0.9
             }
           ]
         }}
      end)
    end

    test "a title the model got right scores ok", %{fixture: fixture} do
      analyze_returning("Flyboys: A True Story of Courage", "James Bradley")

      scored =
        Vision.score_image(%{
          path: fixture,
          name: "reversed",
          expect_book: true,
          expect_isbn: nil,
          expect_title: "Flyboys"
        })

      assert scored.ok,
             "the service returns the title as printed on the cover, with its subtitle; " <>
               "ground truth records the work. Containment, not equality, is the rule — " <>
               "got: #{scored.detail}"
    end

    # ⛔ THE CASE THE WHOLE CHANGE EXISTS FOR. Before identity scoring this
    # fixture passed: `expect_isbn` was nil, so nothing checked WHICH book.
    test "a confidently WRONG book now fails", %{fixture: fixture} do
      analyze_returning("Born Again Bodies", "R. Marie Griffith")

      scored =
        Vision.score_image(%{
          path: fixture,
          name: "reversed",
          expect_book: true,
          expect_isbn: nil,
          expect_title: "Flyboys"
        })

      refute scored.ok,
             "the model named a different book and the harness called it correct — this is " <>
               "exactly the vacuous pass that made recall uncomputable; got: #{scored.detail}"

      assert scored.detail =~ "title_ok=false",
             "a failure must say which identity was expected, or the next reader cannot " <>
               "tell a wrong answer from a missing label"
    end

    test "a book the model could not name at all fails", %{fixture: fixture} do
      analyze_returning(nil, nil)

      scored =
        Vision.score_image(%{
          path: fixture,
          name: "reversed",
          expect_book: true,
          expect_isbn: nil,
          expect_title: "Flyboys"
        })

      refute scored.ok,
             "classifying something as a book while naming nothing is not an " <>
               "identification, and the corpus must not score it as one"
    end

    # ⚖️ ANTI-VACUITY for the three above: without this, a `title_ok` hardcoded
    # to `false` would still red the two failure cases and look correct.
    test "a fixture with no expected title is unaffected", %{fixture: fixture} do
      analyze_returning("Anything At All", "Someone")

      scored =
        Vision.score_image(%{
          path: fixture,
          name: "negative",
          expect_book: true,
          expect_isbn: nil
        })

      assert scored.ok,
             "an absent expectation is a documented hole, not a failure — the unlabelled " <>
               "fixtures must keep scoring as they did until they are labelled"

      refute scored.detail =~ "title_",
             "a fixture with no identity label must not report an identity verdict"
    end
  end

  # ⛔ THE SHADOW MEASUREMENT'S ONLY EVIDENCE. The CPU text pass runs on every
  # request while the VLM still answers, so what it read exists only in the
  # artefact. Drop the key and the experiment produces nothing while every run
  # still reports 8/8 — the same silent shape that already cost this task its
  # `tier`, `timings_ms` and `model_used` fields once each.
  describe "what the artefact keeps about the CPU text pass" do
    setup do
      n = System.unique_integer([:positive])
      path = Path.join(System.tmp_dir!(), "ocr-run-#{n}.json")
      baseline = Path.join(System.tmp_dir!(), "ocr-baseline-#{n}.json")
      System.put_env("EVAL_VISION_RESULT_PATH", path)
      # ⚠️ The baseline too: a PASSING run records one, and the tracked
      # priv/eval/vision_baseline.json is the gate's real comparison point.
      System.put_env("EVAL_VISION_BASELINE_PATH", baseline)

      on_exit(fn ->
        System.delete_env("EVAL_VISION_RESULT_PATH")
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(path)
        File.rm(baseline)
      end)

      {:ok, path: path}
    end

    test "a shadow read survives into the artefact", %{path: path} do
      attempt = %{
        "title" => "The Alchemist",
        "author" => nil,
        "raw_text" => "THE ALCHEMIST Paulo Coelho",
        "confidence" => 0.91,
        "answered" => false,
        "engine" => "tesseract"
      }

      results = [
        %{
          ok: true,
          name: "a",
          stratum: :clear_cover,
          detail: "",
          tier: "ANALYSIS_TIER_VLM_EXTRACT",
          timings_ms: %{"ocr" => 180, "extract" => 7000},
          gpu_cold: false,
          wall_ms: 9000,
          ocr_attempt: attempt
        }
      ]

      Vision.gate(results, true)
      [case_] = Jason.decode!(File.read!(path))["cases"]

      assert case_["ocr_attempt"]["title"] == "The Alchemist",
             "the title the CPU pass read is the measurement; without it the " <>
               "run says only that the VLM answered, which was never in doubt"

      assert case_["ocr_attempt"]["confidence"] == 0.91,
             "the confidence is what a promotion threshold would be set from"

      refute case_["ocr_attempt"]["answered"],
             "a shadow run must record that it did NOT answer — a high " <>
               "confidence with answered=false is exactly the evidence a " <>
               "promotion decision needs"

      assert case_["timings_ms"]["ocr"] == 180,
             "what the tier cost is half the comparison; recall alone cannot " <>
               "rank it against a GPU that charges for an idle tail"
    end

    # ⚖️ ANTI-VACUITY: without this, an `ocr_attempt` hardcoded to the map
    # above would satisfy every assertion in the test before it.
    test "a case with no text pass carries no attempt", %{path: path} do
      Vision.gate(
        [%{ok: true, name: "a", detail: "", tier: "ANALYSIS_TIER_BARCODE", ocr_attempt: nil}],
        true
      )

      [case_] = Jason.decode!(File.read!(path))["cases"]

      assert is_nil(case_["ocr_attempt"]),
             "a barcode answer skips the text pass entirely, and an absent " <>
               "read must not be reported as an empty one"
    end
  end

  # ⛔ SIX FIELDS HAVE BEEN DROPPED FROM THE ARTEFACT, ONE AT A TIME. `tier`,
  # `timings_ms`, `gpu_cold` and `wall_ms` were captured off every response and
  # written to none; `ocr_attempt` and `expect_title` each had to be added after
  # an analysis was already written against them. Six instances is not
  # carelessness — it is that this map is the ONLY place a measured value
  # becomes durable, and omitting one fails nothing: the run still scores, the
  # gate still passes, and the analysis silently has no data.
  #
  # ⚖️ So this asserts the SET rather than one more member. A seventh field
  # added to the payload and forgotten here reds this test, which is the only
  # way the next one gets caught before a measurement is run against it.
  describe "the artefact's field set" do
    @durable_fields ~w(
      name stratum ok unscored detail tier timings_ms gpu_cold wall_ms
      ocr_attempt expect_title expect_isbn
    )

    setup do
      n = System.unique_integer([:positive])
      path = Path.join(System.tmp_dir!(), "fields-#{n}.json")
      System.put_env("EVAL_VISION_RESULT_PATH", path)
      System.put_env("EVAL_VISION_BASELINE_PATH", Path.join(System.tmp_dir!(), "fb-#{n}.json"))

      on_exit(fn ->
        System.delete_env("EVAL_VISION_RESULT_PATH")
        System.delete_env("EVAL_VISION_BASELINE_PATH")
        File.rm(path)
      end)

      {:ok, path: path}
    end

    test "every durable field reaches the artefact", %{path: path} do
      Vision.gate(
        [
          %{
            ok: true,
            name: "a",
            stratum: :clear_cover,
            detail: "",
            tier: "ANALYSIS_TIER_VLM_EXTRACT",
            timings_ms: %{"ocr" => 180},
            gpu_cold: false,
            wall_ms: 9000,
            ocr_attempt: %{"title" => "x", "confidence" => 0.9},
            expect_title: "flyboys",
            expect_isbn: nil
          }
        ],
        true
      )

      [case_] = Jason.decode!(File.read!(path))["cases"]
      present = Map.keys(case_)

      for field <- @durable_fields do
        assert field in present,
               "the artefact dropped #{inspect(field)}. Every value in this set was " <>
                 "measured off a real response and is durable ONLY here — PromEx " <>
                 "counters live in one node's memory and a preview wipes them. " <>
                 "A dropped field is an analysis with no data and a run that still " <>
                 "reports a score. Present: #{inspect(present)}"
      end
    end
  end
end
