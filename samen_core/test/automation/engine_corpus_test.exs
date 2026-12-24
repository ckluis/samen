defmodule Samen.Automation.EngineCorpusTest do
  @moduledoc """
  The engine does what `SamenCore.Support.AutomationCorpus` records for flat workflows (ADR-039 §4.4-§4.7, §5.1): states,
  error kinds, stored outcomes, undo, delivery ids, follow-up events, log lines and the rate breaker.
  """
  use ExUnit.Case, async: false

  alias SamenCore.Support.AutomationCorpus

  setup do
    Samen.TestSandbox.shared!(SamenCore.TestRepo)
    AutomationCorpus.setup!()
  end

  for %{name: name} <- AutomationCorpus.cases() do
    test "recorded: #{name}" do
      corpus_case = corpus_case(unquote(name))
      assert AutomationCorpus.observe(corpus_case, &AutomationCorpus.step_worker/3) == corpus_case.expect
    end

    test "recorded, from a job the release before queued: #{name}" do
      corpus_case = corpus_case(unquote(name))
      assert AutomationCorpus.observe(corpus_case, &AutomationCorpus.queued_before/3) == corpus_case.expect
    end
  end

  # The two guarantees below also hold without the recorded values, so they are stated on their own.
  test "no two emails of a workflow share an id" do
    observed = "each email has the id of its workflow, event and position" |> corpus_case() |> AutomationCorpus.observe(&AutomationCorpus.step_worker/3)
    ids = for {:email, id, _to} <- observed.trace, do: id
    assert length(ids) == 4
    assert ids == Enum.uniq(ids)
  end

  # Its other half is the recorded case "one run more than the limit stops the workflow".
  test "a workflow that made exactly as many runs as it may is not stopped" do
    observed = "as many runs as the limit allows" |> corpus_case() |> AutomationCorpus.observe(&AutomationCorpus.step_worker/3)
    assert length(observed.runs) == 2
    assert observed.workflow == nil
  end

  # What makes the recording a proof: an engine that differs in one respect does not match it.
  describe "an engine that differs is told apart" do
    test "one that runs nothing" do
      for corpus_case <- AutomationCorpus.cases(), do: assert(corpus_case.expect.runs != [], corpus_case.name)
      corpus_case = corpus_case("one action succeeds")
      refute AutomationCorpus.observe(corpus_case, fn _workflow, _args, _attempt -> :ok end) == corpus_case.expect
    end

    test "one that runs the actions in another order" do
      corpus_case = corpus_case("actions run in their order, and an outcome keeps only the plain values an action answered")
      reversed = fn workflow, args, attempt ->
        AutomationCorpus.step_worker(workflow, update_in(args, ["definition", "steps", Access.at(0), "config", "actions"], &Enum.reverse/1), attempt)
      end

      refute AutomationCorpus.observe(corpus_case, reversed) == corpus_case.expect
    end

    test "one that gives a delivery another id" do
      corpus_case = corpus_case("each webhook has the id of its workflow, event and position")
      renamed = fn workflow, args, attempt -> AutomationCorpus.step_worker(workflow, Map.update!(args, "event_id", &(&1 <> "x")), attempt) end
      observed = AutomationCorpus.observe(corpus_case, renamed)
      refute observed.webhooks == corpus_case.expect.webhooks
      assert length(observed.webhooks) == length(corpus_case.expect.webhooks)
    end
  end

  defp corpus_case(name), do: Enum.find(AutomationCorpus.cases(), &(&1.name == name)) || flunk("no case named #{name}")
end
