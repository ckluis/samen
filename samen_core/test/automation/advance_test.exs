defmodule Samen.Automation.AdvanceTest do
  @moduledoc """
  A run moves from step to step through `Samen.Automation.Advance` alone (ADR-061 §6), against a real Postgres. Every
  refusal has a positive control beside it.

    * **One winner** - of two callers that saw the same run, one moves it.
    * **All or nothing** - the run, its history, the audit entry and the next job are written together or not at all.
    * **The pinned definition decides** where the run goes, never the workflow as it is today.
    * **History** - a move is never changed, and no actor writes one.
    * **The release before** reads and writes the run log on the new columns.
  """
  use ExUnit.Case, async: false

  import Ash.Query
  import ExUnit.CaptureLog

  alias Samen.Automation.{Advance, Definition, RunRecord}
  alias SamenCore.Support.AutomationFixture.{Run, Transition, Workflow}
  alias SamenCore.TestRepo

  @actions %{"kind" => "actions", "config" => %{"actions" => []}}
  @steps [
    Map.merge(@actions, %{"key" => "tell", "outcomes" => [%{"key" => "ok", "to" => "ask"}, %{"key" => "failed", "to" => "end_failed"}]}),
    %{
      "key" => "ask",
      "kind" => "person",
      "config" => %{"role" => "admin"},
      "outcomes" => [%{"key" => "yes", "to" => "pause"}, %{"key" => "no", "to" => "end"}, %{"key" => "lost", "to" => "nowhere"}]
    },
    %{"key" => "pause", "kind" => "wait", "config" => %{"mode" => "for", "minutes" => 5}, "outcomes" => [%{"key" => "done", "to" => "check"}]},
    %{"key" => "check", "kind" => "condition", "config" => %{"conditions" => []}, "outcomes" => [%{"key" => "true", "to" => "end"}, %{"key" => "false", "to" => "tell"}]}
  ]

  defmodule NextStep do
    @moduledoc "A job that goes on with a run; it is only enqueued here."
    use Oban.Worker, queue: :automation

    @impl true
    def perform(_job), do: :ok
  end

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    prev = Application.get_env(:samen_core, Samen.Automation)

    Application.put_env(:samen_core, Samen.Automation,
      workflow_module: Workflow,
      run_module: Run,
      transition_module: Transition,
      repo: TestRepo
    )

    on_exit(fn ->
      if prev, do: Application.put_env(:samen_core, Samen.Automation, prev), else: Application.delete_env(:samen_core, Samen.Automation)
    end)

    {:ok, org: Ash.UUID.generate()}
  end

  describe "a move" do
    test "is asked for with a number, an outcome and a known cause", %{org: org} do
      run = run!(org)

      for {seq, outcome, cause} <- [{"0", "start", :engine}, {0, :start, :engine}, {0, "start", :nobody}],
          do: assert_raise(FunctionClauseError, fn -> Advance.take(run, seq, outcome, cause, next_job: fn _ -> nil end) end)

      assert {:ok, %{step_seq: 1}} = Advance.take(run, 0, "start", :engine, next_job: fn _ -> nil end)
    end

    test "without the number of moves or without the new state is no valid change, and both are named", %{org: org} do
      run = run!(org)
      missing = fn args -> for %{field: field} <- Ash.Changeset.for_update(run, :advance, args, authorize?: false).errors, do: field end
      assert missing.(%{to: :running}) == [:seq]
      assert missing.(%{seq: 0}) == [:to]
      # CONTROL
      assert missing.(%{seq: 0, to: :running}) == []
    end

    test "reads the organisation and the definition when the caller's copy of the run does not have them", %{org: org} do
      %{id: id} = run!(org)
      run = Run |> filter(id == ^id) |> select([:state, :step_seq, :current_step, :workflow_id, :outcome, :started_at]) |> Ash.read_one!(authorize?: false)
      assert %Ash.NotLoaded{} = run.org_id
      assert %Ash.NotLoaded{} = run.definition
      assert {:ok, %{org_id: ^org, current_step: "tell"}} = Advance.take(run, 0, "start", :engine, next_job: fn _ -> nil end)
    end

    test "takes a run from step to step, and each one is in the history, the audit log and the queue", %{org: org} do
      run = run!(org)
      person = Ash.UUID.generate()
      wake_at = ~U[2027-01-01 00:00:00Z]

      assert {:ok, run} = take(run, 0, "start", :engine)
      assert %{state: :running, current_step: "tell", step_seq: 1, started_at: %DateTime{}, finished_at: nil} = run
      assert {:ok, run} = take(run, 1, "ok", :engine, waits: %{assignee_role: :admin, wake_at: wake_at}, next_job: fn _ -> nil end)
      assert %{state: :waiting, current_step: "ask", step_seq: 2, assignee_role: :admin, wake_at: ^wake_at} = run
      assert {:ok, run} = take(run, 2, "yes", :click, actor_id: person, waits: %{wake_at: wake_at}, next_job: fn _ -> nil end)
      assert %{state: :waiting, current_step: "pause", assignee_role: nil, wake_at: ^wake_at} = run
      assert {:ok, run} = take(run, 3, "done", :clock)
      assert %{state: :running, current_step: "check", wake_at: nil} = run
      assert {:ok, run} = take(run, 4, "true", :engine, next_job: fn _ -> nil end)
      assert %{state: :succeeded, current_step: nil, step_seq: 5, error_kind: nil, finished_at: %DateTime{}, duration_ms: ms} = run
      assert is_integer(ms)

      assert Enum.map(moves(run), &{&1.seq, &1.from_state, &1.from_step, &1.outcome, &1.to_state, &1.to_step, &1.cause, &1.actor_id}) == [
               {1, :queued, nil, "start", :running, "tell", :engine, nil},
               {2, :running, "tell", "ok", :waiting, "ask", :engine, nil},
               {3, :waiting, "ask", "yes", :waiting, "pause", :click, person},
               {4, :waiting, "pause", "done", :running, "check", :clock, nil},
               {5, :running, "check", "true", :succeeded, nil, :engine, nil}
             ]

      assert [%{detail: third, actor_id: ^person, correlation_id: ^org}] = Enum.filter(audit(run), &(&1.detail =~ "seq=3"))
      assert third == "automation.run.moved workflow=#{run.workflow_id} seq=3 from=ask to=pause outcome=yes cause=click state=waiting"
      assert length(audit(run)) == 5
      assert jobs(run) == [1, 4]
    end

    test "a run of a list of actions is one step that ends the run, with its outcomes and its error kind", %{org: org} do
      flat = %{"actions" => [%{"kind" => "notify"}], "conditions" => [], "resource_key" => nil}
      outcomes = [%{index: 0, kind: "notify", status: :failed, error_kind: :write_failed, detail: "jane@example.test"}]

      {:ok, run} = take(run!(org, flat), 0, "start", :engine)
      assert run.current_step == "s1"
      assert {:ok, run} = take(run, 1, "failed", :engine, outcomes: outcomes, error_kind: :write_failed)
      assert %{state: :failed, error_kind: :write_failed, current_step: nil} = run
      assert [stored] = reload(run).outcome
      assert stored == %{"index" => 0, "kind" => "notify", "status" => "failed", "error_kind" => "write_failed"}

      {:ok, run} = take(run!(org, flat), 0, "start", :engine)
      assert {:ok, %{state: :succeeded, error_kind: nil}} = take(run, 1, "ok", :engine, error_kind: :write_failed)
      {:ok, run} = take(run!(org, flat), 0, "start", :engine)
      assert {:ok, %{state: :failed, error_kind: :action_failed}} = take(run, 1, "failed", :engine, error_kind: {:rejected, "jane@example.test"})
    end

    test "the definition the run is pinned to decides, not the workflow as it is now", %{org: org} do
      run = run!(org)
      {:ok, run} = take(run, 0, "start", :engine)
      TestRepo.query!("DELETE FROM awf_workflow WHERE awf_id = $1", [Ecto.UUID.dump!(run.workflow_id)])

      assert {:ok, %{current_step: "ask"}} = take(run, 1, "ok", :engine)
    end

    test "an open key is given back when the run ends, and two open runs cannot hold the same one", %{org: org} do
      [first, second] = for _ <- 1..2, do: run!(org)
      hold!(first, "same")
      assert_raise Postgrex.Error, ~r/sar_run_unique_open_key_index/, fn -> TestRepo.transaction(fn -> hold!(second, "same") end) end

      {:ok, first} = take(reload(first), 0, "start", :engine)
      assert first.open_key == "same"
      {:ok, first} = take(first, 1, "failed", :engine)
      assert first.open_key == nil
      hold!(second, "same")
    end
  end

  describe "one winner" do
    test "of two callers that saw the same run, one moves it; the next move goes through", %{org: org} do
      {:ok, seen} = take(run!(org), 0, "start", :engine)
      {:ok, seen} = take(seen, 1, "ok", :engine)

      assert {:ok, moved} = take(seen, 2, "yes", :click)
      assert {:error, :stale_step} = take(seen, 2, "no", :click)
      assert {:error, :stale_step} = take(seen, 2, "yes", :clock)
      assert %{state: :waiting, current_step: "pause", step_seq: 3} = reload(seen)
      assert length(moves(seen)) == 3 and length(audit(seen)) == 3 and jobs(seen) == [1, 2, 3]

      # The positive control: a caller that saw the run as it is now moves it.
      assert {:ok, %{step_seq: 4}} = take(moved, 3, "done", :clock)
    end

    test "a caller that names another move number than the run's is told, whichever copy it holds", %{org: org} do
      {:ok, run} = take(run!(org), 0, "start", :engine)

      assert {:error, :stale_step} = take(run, 0, "ok", :engine)
      assert {:error, :stale_step} = take(run, 2, "ok", :engine)
      assert {:ok, _} = take(run, 1, "ok", :engine)
    end

    test "a run in the same step again is another visit: the move of the first visit is stale", %{org: org} do
      {:ok, first} = take(run!(org), 0, "start", :engine)

      last =
        for {outcome, seq} <- [{"ok", 1}, {"yes", 2}, {"done", 3}, {"false", 4}], reduce: first do
          run -> elem({:ok, _} = take(run, seq, outcome, :engine), 1)
        end

      assert %{current_step: "tell", state: :running, step_seq: 5} = last
      assert {:error, :stale_step} = take(first, 1, "ok", :engine)
      assert {:ok, _} = take(last, 5, "ok", :engine)
    end

    test "a run whose step another job has begun is not moved by a copy read before", %{org: org} do
      run = run!(org)
      SamenCore.Support.AutomationCorpus.started!(run)

      assert {:error, :stale_step} = take(run, 0, "start", :engine)
      assert reload(run).state == :running and length(moves(run)) == 1
    end

    test "a run that ended without a move is not moved by a copy read before", %{org: org} do
      run = run!(org)
      other = run!(org)
      RunRecord.skip!(run, :workflow_paused)
      assert %{state: :skipped, step_seq: 0} = reload(run)

      assert {:error, :stale_step} = take(run, 0, "start", :engine)
      assert %{state: :skipped, step_seq: 0} = reload(run)
      assert moves(run) == [] and jobs(run) == []

      # the positive control: a copy of a run that is still where it was moves it
      assert {:ok, %{state: :running}} = take(other, 0, "start", :engine)
    end
  end

  describe "all or nothing" do
    test "a job that cannot be enqueued takes the move back; one that can goes with it", %{org: org} do
      run = run!(org)

      for bad <- [fn _run -> Oban.Job.new(%{}) end, fn _run -> raise "jane@example.test" end] do
        log = capture_log(fn -> assert {:error, :unavailable} = take(run, 0, "start", :engine, next_job: bad) end)
        assert log =~ "write=automation_run_advance org=#{org}"
        refute log =~ "jane@example.test"
        assert %{state: :queued, step_seq: 0, current_step: nil, started_at: nil} = reload(run)
        assert moves(run) == [] and audit(run) == [] and jobs(run) == []
      end

      assert {:ok, _} = take(run, 0, "start", :engine)
      assert length(moves(run)) == 1 and length(audit(run)) == 1 and jobs(run) == [1]
    end

    test "a history row that cannot be written takes the move back", %{org: org} do
      run = run!(org)
      record!(run, 1)

      log = capture_log(fn -> assert {:error, :unavailable} = take(run, 0, "start", :engine) end)
      assert log =~ "automation_run_advance"
      assert %{state: :queued, step_seq: 0} = reload(run)
      assert audit(run) == [] and jobs(run) == []

      assert {:ok, _} = take(run!(org), 0, "start", :engine)
    end

    test "the caller says which job goes on, or that none does", %{org: org} do
      run = run!(org)
      assert_raise KeyError, ~r/next_job/, fn -> Advance.take(run, 0, "start", :engine, []) end
      assert reload(run).state == :queued
      assert {:ok, _} = Advance.take(run, 0, "start", :engine, next_job: fn _ -> nil end)
      assert jobs(run) == []
    end
  end

  describe "what a run waits for" do
    test "a name it cannot wait for is refused before anything is written; a known one is stored", %{org: org} do
      {:ok, run} = take(run!(org), 0, "start", :engine)
      assert_raise ArgumentError, ~r/wake_up/, fn -> take(run, 1, "ok", :engine, waits: %{wake_up: DateTime.utc_now()}) end
      assert reload(run).step_seq == 1

      record = Ash.UUID.generate()
      waits = %{wait_resource: "samen:target", wait_record_id: record, wait_event: :updated, assignee_id: record, lease_until: ~U[2027-01-01 00:00:00Z]}
      assert {:ok, _} = take(run, 1, "ok", :engine, waits: waits)
      assert Map.take(reload(run), Map.keys(waits)) == waits
    end

    test "a run that has ended waits for nothing", %{org: org} do
      {:ok, run} = take(run!(org), 0, "start", :engine, waits: %{lease_until: ~U[2027-01-01 00:00:00Z]})
      assert run.lease_until
      assert {:ok, %{state: :failed, lease_until: nil, wake_at: nil}} = take(run, 1, "failed", :engine, waits: %{wake_at: ~U[2027-01-01 00:00:00Z]})
    end
  end

  describe "a move that leads nowhere" do
    test "an outcome the step does not have, a step the definition does not have, and a run that has ended", %{org: org} do
      run = run!(org)
      assert {:error, :unknown_outcome} = take(run, 0, "ok", :engine)
      {:ok, run} = take(run, 0, "start", :engine)
      assert {:error, :unknown_outcome} = take(run, 1, "start", :engine)
      assert {:error, :unknown_outcome} = take(run, 1, "yes", :click)
      {:ok, run} = take(run, 1, "ok", :engine)
      assert {:error, :invalid_definition} = take(run, 2, "lost", :click)
      assert length(moves(run)) == 2

      {:ok, run} = take(run, 2, "no", :click)
      assert run.state == :succeeded
      assert {:error, :finished} = take(run, 3, "no", :click)
    end

    test "a run pinned to a definition without steps", %{org: org} do
      for definition <- [%{}, %{"steps" => []}, %{"steps" => ["x"]}, %{"steps" => [%{"key" => "a", "kind" => "other"}]}, %{"actions" => ["x"]}] do
        assert {:error, :invalid_definition} = take(run!(org, definition), 0, "start", :engine)
      end

      assert {:ok, _} = take(run!(org, %{"actions" => []}), 0, "start", :engine)
    end

    test "an app that names no history does not move a run", %{org: org} do
      run = run!(org)
      config = Application.get_env(:samen_core, Samen.Automation)

      Application.put_env(:samen_core, Samen.Automation, Keyword.delete(config, :transition_module))
      assert {:error, :not_configured} = take(run, 0, "start", :engine)
      assert reload(run).state == :queued

      Application.put_env(:samen_core, Samen.Automation, config)
      assert {:ok, _} = take(run, 0, "start", :engine)
    end
  end

  describe "who writes" do
    test "no actor moves a run, opens one or writes the history; the engine does, and a member reads both", %{org: org} do
      run = run!(org)

      for role <- [:member, :admin, :owner] do
        scope = scope(org, role)
        move = Ash.Changeset.for_update(run, :advance, %{seq: 0, to: :succeeded}, scope: scope)
        assert {:error, %Ash.Error.Forbidden{}} = Ash.update(move)
        assert {:error, %Ash.Error.Forbidden{}} = Transition |> Ash.Changeset.for_create(:record, transition(run, 1), scope: scope) |> Ash.create()
        open = %{org_id: org, workflow_id: run.workflow_id, dispatch_key: "k"}
        assert {:error, %Ash.Error.Forbidden{}} = Run |> Ash.Changeset.for_create(:record, open, scope: scope) |> Ash.create()
      end

      assert %{state: :queued, step_seq: 0} = reload(run)
      assert {:ok, _} = take(run, 0, "start", :engine)

      member = scope(org, :member)
      assert [%{seq: 1}] = Transition |> filter(run_id == ^run.id) |> Ash.read!(scope: member)
      assert [%{step_seq: 1}] = Run |> filter(id == ^run.id) |> Ash.read!(scope: member)
      other = scope(Ash.UUID.generate(), :owner)
      assert Transition |> filter(run_id == ^run.id) |> Ash.read!(scope: other) == []
    end

    test "a move is never changed: the resource has no action for it, and the database refuses it", %{org: org} do
      {:ok, run} = take(run!(org), 0, "start", :engine)
      [move] = moves(run)

      assert Transition |> Ash.Resource.Info.actions() |> Enum.map(&{&1.type, &1.name}) |> Enum.sort() == [action: :reveal_transition, create: :record, read: :read]
      assert_raise ArgumentError, fn -> Ash.Changeset.for_update(move, :update, %{outcome: "failed"}) end
      assert_raise ArgumentError, fn -> Ash.Changeset.for_destroy(move, :destroy, %{}) end

      assert_raise Postgrex.Error, ~r/atr_transition is append-only/, fn ->
        TestRepo.transaction(fn -> TestRepo.query!("UPDATE atr_transition SET atr_outcome = 'failed' WHERE atr_id = $1", [Ecto.UUID.dump!(move.id)]) end)
      end

      assert [%{outcome: "start"}] = moves(run)
      assert {:ok, _} = take(run, 1, "ok", :engine)
    end

    test "the history has one column for personal data, the vaulted note, and its catalog rows name every column" do
      sql = "SELECT column_name FROM information_schema.columns WHERE table_name = 'atr_transition' ORDER BY 1"
      columns = List.flatten(TestRepo.query!(sql).rows)
      assert columns == ~w(atr_actor_id atr_cause atr_from_state atr_from_step atr_id atr_inserted_at atr_org_id atr_outcome atr_run_id atr_seq atr_to_state
                           atr_to_step atr_updated_at pii_atr_note)

      catalog = "SELECT fld_column_name FROM fld_field WHERE fld_table_name = 'atr_transition' ORDER BY 1"
      assert List.flatten(TestRepo.query!(catalog).rows) == columns
    end

    test "a move is recorded once: the same number twice for one run is refused, for another run it is not", %{org: org} do
      run = run!(org)
      record!(run, 1)
      assert {:error, %Ash.Error.Invalid{}} = Transition |> Ash.Changeset.for_create(:record, transition(run, 1), authorize?: false) |> Ash.create()
      record!(run, 2)
      record!(run!(org), 1)
    end
  end

  describe "the release before, on the new columns" do
    # The statements of the release before this one, with the columns it knows.
    @insert """
    INSERT INTO sar_run (sar_workflow_id, sar_dispatch_key, sar_trigger_kind, sar_subject_ref, sar_depth, sar_outcome, sar_definition,
                         sar_definition_digest, sar_state, sar_id, sar_org_id, sar_inserted_at, sar_updated_at)
    VALUES ($1, 'key-1', 'resource_event', 'samen:x:1', 0, '[]', $2, 'digest', 'queued', $3, $4, now(), now())
    ON CONFLICT (sar_dispatch_key) DO UPDATE SET sar_dispatch_key = EXCLUDED.sar_dispatch_key RETURNING sar_id
    """
    @start "UPDATE sar_run SET sar_state = 'running', sar_started_at = now(), sar_updated_at = now() WHERE sar_id = $1 AND sar_state = 'queued'"
    @finalize """
    UPDATE sar_run SET sar_state = 'succeeded', sar_finished_at = now(), sar_duration_ms = 1, sar_outcome = '[]', sar_error_kind = NULL, sar_updated_at = now()
    WHERE sar_id = $1 AND sar_state = 'running'
    """

    test "opens, starts and ends a run with the columns it knows, and this release reads and moves what it left", %{org: org} do
      id = Ash.UUID.generate()
      params = [Ecto.UUID.bingenerate(), %{"steps" => @steps}, Ecto.UUID.dump!(id), Ecto.UUID.dump!(org)]

      assert %{num_rows: 1} = TestRepo.query!(@insert, params)
      assert %{num_rows: 1} = TestRepo.query!(@insert, params)
      assert %{state: :queued, step_seq: 0, current_step: nil, chain: [], open_key: nil, wake_at: nil} = reload(%{id: id})

      assert %{num_rows: 1} = TestRepo.query!(@start, [Ecto.UUID.dump!(id)])
      assert %{num_rows: 1} = TestRepo.query!(@finalize, [Ecto.UUID.dump!(id)])
      assert %{state: :succeeded, step_seq: 0} = run = reload(%{id: id})
      assert {:error, :finished} = take(run, 0, "start", :engine)

      left_queued = Ash.UUID.generate()
      TestRepo.query!(String.replace(@insert, "key-1", "key-2"), List.replace_at(params, 2, Ecto.UUID.dump!(left_queued)))
      assert {:ok, %{current_step: "tell"}} = take(reload(%{id: left_queued}), 0, "start", :engine)
    end

    test "every column this release adds is empty or has a default, so a row can be written without it" do
      %{rows: rows} =
        TestRepo.query!("SELECT column_name FROM information_schema.columns WHERE table_name = 'sar_run' AND is_nullable = 'NO' AND column_default IS NULL")

      assert rows |> List.flatten() |> Enum.sort() == ~w(sar_dispatch_key sar_inserted_at sar_org_id sar_updated_at sar_workflow_id)
    end
  end

  # ---------------------------------------------------------------------------

  defp take(run, seq, outcome, cause, opts \\ []) do
    Advance.take(run, seq, outcome, cause, Keyword.put_new(opts, :next_job, &NextStep.new(%{run_id: &1.id, seq: &1.step_seq})))
  end

  defp run!(org, definition \\ %{"v" => 2, "steps" => @steps}) do
    wf =
      Workflow
      |> Ash.Changeset.for_create(:create, %{org_id: org, name: "wf", trigger_kind: :manual}, authorize?: false)
      |> Ash.create!()

    args = %{"org_id" => org, "event_id" => Ash.UUID.generate(), "trigger_kind" => "manual", Definition.pin_key() => definition, Definition.digest_key() => "digest"}
    reload(RunRecord.open!(wf, args))
  end

  defp transition(run, seq) do
    %{org_id: run.org_id, run_id: run.id, seq: seq, from_state: :queued, to_state: :running, outcome: "start", cause: :engine}
  end

  defp record!(run, seq), do: Transition |> Ash.Changeset.for_create(:record, transition(run, seq), authorize?: false) |> Ash.create!()

  defp reload(%{id: id}), do: Run |> filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp moves(run), do: Transition |> filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false)
  defp audit(run), do: Samen.AuditEvent.for_subject(TestRepo, run.id)
  defp hold!(run, key), do: TestRepo.query!("UPDATE sar_run SET sar_open_key = $1 WHERE sar_id = $2", [key, Ecto.UUID.dump!(run.id)])

  defp jobs(run) do
    TestRepo.query!("SELECT (args->>'seq')::int FROM oban_jobs WHERE args->>'run_id' = $1 ORDER BY 1", [run.id]).rows |> List.flatten()
  end

  defp scope(org, role), do: Samen.Scope.new(%{id: Ash.UUID.generate(), org_id: org, role: role})
end
