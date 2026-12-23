defmodule Samen.Meta.GenJourneyTest do
  @moduledoc """
  The signed-in journey check (`samen_core/priv/gen_app_journey.exs`) is a GATE, so it must not be able to pass
  vacuously. These tests drive its runner with fake steps and prove each frontier rule, each refuted by a sabotage
  (`scripts/sabotages/`):

    * every step before a frontier must pass;
    * the frontier step must FAIL, and with the declared reason;
    * a frontier step that passes fails the run ("move the frontier");
    * a step that cannot run (crash, no context returned, a missing input) is a failure, never a skip;
    * steps after the frontier are not run and are counted;
    * strict mode ignores the frontier and requires every step to pass.

  The script is loaded with `JOURNEY_LIB_ONLY=1`, which defines its modules and runs nothing.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../priv/gen_app_journey.exs", __DIR__)
  @frontier Path.expand("../../priv/gen_journey_frontier.exs", __DIR__)

  setup_all do
    :global.trans({:gen_journey_lib, self()}, fn ->
      unless Code.ensure_loaded?(Module.concat(Journey, :Runner)) do
        System.put_env("JOURNEY_LIB_ONLY", "1")

        try do
          Code.require_file(@script)
        after
          System.delete_env("JOURNEY_LIB_ONLY")
        end
      end
    end)

    :ok
  end

  defp j(mod, fun, args), do: apply(Module.concat(Journey, mod), fun, args)

  defp passing(counter, id), do: fn ctx -> send(counter, {:ran, id}); Map.put(ctx, id, true) end
  defp failing(counter, id, msg), do: fn _ctx -> send(counter, {:ran, id}); raise Module.concat(Journey, :Fail), message: msg end

  # A strand of three steps; `funs` replaces the step functions by id.
  defp strand(funs), do: [{:s, for(id <- [:a, :b, :c], do: {id, "step #{id}", Map.fetch!(funs, id)})}]

  defp all_pass(counter), do: %{a: passing(counter, :a), b: passing(counter, :b), c: passing(counter, :c)}

  defp ran(acc \\ []) do
    receive do
      {:ran, id} -> ran([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp run(strands, frontier, opts \\ []), do: j(:Runner, :run, [strands, frontier, opts])

  describe "the frontier rules" do
    test "a run with every step passing and no frontier is clean" do
      r = run(strand(all_pass(self())), nil)
      assert r.violations == []
      assert [%{passed: 3, unreached: 0}] = r.reports
    end

    test "a frontier step that fails with its declared reason, and steps before it that pass, are accepted and the rest is not run" do
      funs = %{all_pass(self()) | b: failing(self(), :b, "boom: the declared reason, with detail")}
      r = run(strand(funs), %{s: {:b, "the declared reason"}})

      assert r.violations == []
      assert ran() == [:a, :b], "step c lies after the frontier and must not run"
      assert [%{passed: 1, unreached: 1, declared: {:b, _}}] = r.reports
    end

    test "a frontier step that passes fails the run and says to move the frontier" do
      r = run(strand(all_pass(self())), %{s: {:b, "the declared reason"}})

      assert [text] = r.violations
      assert text =~ "step b PASSED"
      assert text =~ "move the frontier"
    end

    test "a frontier step that fails for a different reason fails the run" do
      funs = %{all_pass(self()) | b: failing(self(), :b, "some other failure")}
      r = run(strand(funs), %{s: {:b, "the declared reason"}})

      assert [text] = r.violations
      assert text =~ "different reason"
      assert text =~ "the declared reason"
      assert text =~ "some other failure"
    end

    test "a step before the frontier that fails fails the run, and the strand stops there" do
      funs = %{all_pass(self()) | a: failing(self(), :a, "a broke")}
      r = run(strand(funs), %{s: {:c, "the declared reason"}})

      assert [text] = r.violations
      assert text =~ "step a failed"
      assert text =~ "a broke"
      assert ran() == [:a]
    end

    test "a step that cannot run is a failure, never a pass or a skip: a crash, no context, a missing input" do
      crash = fn _ -> raise ArgumentError, "no such thing" end
      no_context = fn _ -> :skipped end
      nil_result = fn _ -> nil end
      gone = fn _ -> exit(:gone) end
      missing_input = fn ctx -> j(:A, :need!, [ctx, [:owner, :landing], "t6"]) && ctx end

      for {label, fun} <- [{:crash, crash}, {:no_context, no_context}, {:nil_result, nil_result}, {:exit, gone}, {:missing_input, missing_input}] do
        funs = %{all_pass(self()) | a: fun}
        r = run(strand(funs), nil)

        assert [text] = r.violations, "#{label}: a step that cannot run must fail the run"
        assert text =~ "step a failed", "#{label}"
        assert [%{passed: 0, failed: [:a]}] = r.reports
      end
    end

    test "strict mode ignores the frontier and requires every step to pass" do
      funs = %{all_pass(self()) | b: failing(self(), :b, "the declared reason")}

      # the same run is clean under its frontier ...
      assert run(strand(funs), %{s: {:b, "the declared reason"}}).violations == []
      ran()
      # ... and a violation in strict mode, with every step attempted
      r = run(strand(funs), %{s: {:b, "the declared reason"}}, strict: true)
      assert [text] = r.violations
      assert text =~ "step b failed"
      assert ran() == [:a, :b, :c]

      # strict with everything passing is clean, and a frontier that WOULD be violated is not consulted
      assert run(strand(all_pass(self())), %{s: {:b, "the declared reason"}}, strict: true).violations == []
    end

    test "a strand blocked by a step stays unreached while the step fails, and fails the run when the step passes" do
      strands = [
        {:t, [{:t1, "t1", failing(self(), :t1, "no")}]},
        {:x, [{:x1, "x1", passing(self(), :x1)}, {:x2, "x2", passing(self(), :x2)}]}
      ]

      r = run(strands, %{t: {:t1, "no"}, x: {:blocked_by, :t1}})
      assert r.violations == []
      assert [_, %{strand: :x, passed: 0, unreached: 2}] = r.reports
      assert ran() == [:t1]

      passing_blocker = [{:t, [{:t1, "t1", passing(self(), :t1)}]}, List.last(strands)]
      r = run(passing_blocker, %{t: :complete, x: {:blocked_by, :t1}})
      assert Enum.any?(r.violations, &(&1 =~ "blocked by t1, but t1 passes"))
    end

    test "a frontier naming an unknown strand or step, or with an empty reason, is refused before anything runs" do
      for bad <- [
            %{nope: :complete},
            %{s: {:zzz, "reason"}},
            %{s: {:b, ""}},
            %{s: {:blocked_by, :zzz}},
            %{s: :nonsense},
            [s: :complete]
          ] do
        r = run(strand(all_pass(self())), bad)
        assert r.violations != [], "#{inspect(bad)} must be refused"
        assert r.reports == []
        assert ran() == []
      end
    end

    test "the summary states, per strand, the steps passed, the frontier step and the steps not yet reachable" do
      funs = %{all_pass(self()) | b: failing(self(), :b, "the declared reason")}
      r = run(strand(funs), %{s: {:b, "the declared reason"}})
      assert j(:Runner, :summary, [r.reports]) == "s 1/3 passed, frontier b, 1 not yet reachable"
    end
  end

  describe "the journey as committed" do
    test "the step order is defined once: unique ids, each one a function of the steps module, titles for all" do
      order = j(:Steps, :order, [])
      ids = order |> Enum.flat_map(&elem(&1, 1))

      assert ids == Enum.uniq(ids)
      assert Keyword.keys(order) == [:tenant, :operator, :crawl, :record, :people]

      for id <- ids do
        assert function_exported?(Module.concat(Journey, :Steps), id, 1), "step #{id} has no implementation"
        assert is_binary(j(:Steps, :titles, [])[id])
      end

      assert for({_, steps} <- j(:Steps, :strands, []), {id, _, _} <- steps, do: id) == ids
    end

    test "the committed frontier is well formed against that order" do
      {frontier, _} = Code.eval_file(@frontier)
      assert j(:Verdict, :validate, [frontier, j(:Steps, :order, [])]) == []
      assert Map.keys(frontier) |> Enum.sort() == [:crawl, :operator, :people, :record, :tenant]
    end

    test "the journey refuses to run with a mail-delivery override or without its settings" do
      source = File.read!(@script)
      assert source =~ "refusing to run, a mail-delivery override is present"
      assert source =~ ":delivery_env"
      # the only runtime overrides it applies are the ones it prints
      for printed <- ["endpoint: server true", "repo: pool", "key directory:", "gate:"], do: assert(source =~ printed)
    end
  end
end
