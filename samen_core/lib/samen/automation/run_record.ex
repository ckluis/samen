defmodule Samen.Automation.RunRecord do
  @moduledoc """
  The `Automation.Run` row lifecycle (ADR-039 §8.1/§4.6 tier 2; T42). The ONLY
  writer of Run rows — called from `Samen.Automation.Engine`,
  `Samen.Automation.DispatchWorker` (the no-enqueue skips, §4.7 guards 1-2), and
  `Samen.Automation.Breaker` (the rate-trip skip, §4.7 guard 3). Every write runs
  `authorize?: false` — Run's own policies bypass create/update entirely
  (`Automation.Scopes.Blueprint.define_run/5`), so this module IS the write
  chokepoint by convention, not by a policy the resource itself enforces.

  ## Total, and the row decides who executes (ADR-039 §4.6)

  No function here raises: an unwired `run_module`, a failed write or a rejected
  transition (e.g. finalizing an already-terminal row) answer `nil`, an error value
  or a no-op, reported by name.

  The row is also the claim on the work. `claim/1` moves `:queued` to `:running`
  under a compare-and-set, and `Samen.Automation.Engine` runs the actions only
  after it answered `{:ok, _}`. A host without a run log has no row to claim and
  keeps Oban's uniqueness alone.

  ## The pinned definition (T162)

  `open!/2` copies the dispatch envelope's `definition` + `definition_digest` onto
  the row — the snapshot `Samen.Automation.DispatchWorker` stamped at enqueue, so a
  historical Run row resolves to exactly the definition that ran rather than to
  whatever the Workflow says today. It is read from the ARGS, never re-derived from
  the live `wf` struct: see `Samen.Automation.Definition`.

  ## Tier-2 dedupe (ADR-039 §4.6)

  `dispatch_key/2` = `sha256(workflow_id <> ":" <> event_id)`, unique-indexed on
  `Automation.Run`. `open!/2` upserts on that identity (the resource's `:record`
  action is `upsert?(true)`) — a concurrent duplicate dispatch (Oban's own tier-1
  unique can still race under retry/redelivery) lands on the SAME row instead of
  violating the index or creating a second log entry for one logical run.
  """

  require Ash.Query
  import Ash.Query

  alias Samen.Automation
  alias Samen.Automation.{Definition, ErrorKind}

  @doc "The tier-2 dedupe key (ADR-039 §4.6): sha256(workflow_id <> event_id), hex."
  @spec dispatch_key(String.t() | nil, String.t() | nil) :: String.t()
  def dispatch_key(workflow_id, event_id) do
    :crypto.hash(:sha256, "#{workflow_id}:#{event_id}")
    |> Base.encode16(case: :lower)
  end

  @doc """
  Open (find-or-create, upsert on `dispatch_key`) the Run row for a workflow
  about to execute. `args` is the dispatch envelope (org_id, event_id,
  trigger_kind, subject_ref, depth, ...). Returns the Run row, or `nil` if the
  engine is unwired or the write failed (never raises).
  """
  @spec open!(map(), map(), keyword()) :: struct() | nil
  def open!(wf, args, opts \\ []) do
    case Automation.run_module(opts) do
      nil ->
        nil

      run_mod ->
        do_open(run_mod, wf, args, opts)
    end
  end

  defp do_open(run_mod, wf, args, _opts) do
    key = dispatch_key(to_string(wf.id), args["event_id"])
    # The envelope's own org_id (ADR-039 §4.2, always present) — preferred
    # over `wf.org_id`, which is not guaranteed selected on every caller's
    # struct (only `Engine.load_workflow/3` explicitly ensures it).
    org_id = args["org_id"] || safe_org_id(wf)

    run_mod
    |> Ash.Changeset.for_create(
      :record,
      %{
        org_id: org_id,
        workflow_id: wf.id,
        dispatch_key: key,
        trigger_kind: trigger_atom(args["trigger_kind"]),
        subject_ref: args["subject_ref"] || (args["record_id"] && "samen:record:#{args["record_id"]}"),
        depth: args["depth"] || 0,
        chain: Enum.map(List.wrap(args["chain"] || []), &to_string/1),
        started_by: args["started_by"],
        # T162 — the pinned definition comes from the ENVELOPE, never from `wf`.
        # That is the whole guarantee: the row's pin is derived from the same
        # args the worker executes, so the record and the execution cannot
        # disagree about which definition ran. Re-deriving it from the live `wf`
        # here would silently reintroduce the read-at-perform-time bug on the
        # observability side.
        definition: args[Definition.pin_key()],
        definition_digest: args[Definition.digest_key()]
      },
      authorize?: false
    )
    |> Ash.create(authorize?: false)
    |> case do
      {:ok, run} ->
        run

      # A concurrent duplicate dispatch lost the create and finds the winner's row. No row to find means the run was NOT
      # recorded: a failed write, reported by name (the reason is an Ash error that prints the pinned definition).
      {:error, reason} ->
        with nil <- find_by_key(run_mod, org_id, key) do
          Samen.Observability.Failure.report_write(:run_record_open, org_id, reason)
          nil
        end
    end
  rescue
    # names only: `Exception.message/1` of a KeyError/MatchError prints the offending value (here the workflow, whose
    # actions carry webhook URLs), and this line used to be a debug line.
    e ->
      Samen.Observability.Failure.report_write(:run_record_open, args["org_id"], e)
      nil
  end

  defp safe_org_id(%{org_id: org_id}) when is_binary(org_id), do: org_id
  defp safe_org_id(_), do: nil

  defp find_by_key(run_mod, org_id, key) do
    run_mod
    |> filter(org_id == ^org_id)
    |> filter(dispatch_key == ^key)
    |> Ash.read!(authorize?: false)
    |> List.first()
  rescue
    e ->
      Samen.Observability.Failure.report(:run_record_find_by_key, org_id, e)
      nil
  end

  @doc """
  Claim an opened run for execution: `:queued -> :running`, stamping `started_at`, only while the stored row is still
  `:queued`. One caller gets `{:ok, run}` and may run the actions.

    * `{:error, :already_started}` - another job claimed the run, or it has finished; the caller runs nothing.
    * `{:error, :unavailable}` - the claim could not be written (reported by name); nobody may run the actions yet.
    * `{:ok, nil}` for `nil` - the host has no run log, so there is no row to claim.
  """
  @spec claim(struct() | nil) :: {:ok, struct() | nil} | {:error, :already_started | :unavailable}
  def claim(nil), do: {:ok, nil}

  def claim(%{state: state}) when state != :queued, do: {:error, :already_started}

  def claim(run), do: compare_and_set(run, :start, %{})

  defp compare_and_set(run, action, params) do
    run
    |> Ash.Changeset.for_update(action, params, authorize?: false)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, moved} ->
        {:ok, %{moved | org_id: run.org_id}}

      {:error, reason} ->
        if stale?(reason) do
          {:error, :already_started}
        else
          Samen.Observability.Failure.report_write(:run_record_claim, safe_org_id(run), reason)
          {:error, :unavailable}
        end
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:run_record_claim, safe_org_id(run), e)
      {:error, :unavailable}
  end

  @doc "The run a step job names, in its organisation, with what the engine needs of it. `{:ok, nil}` when there is none."
  @spec fetch(String.t(), String.t()) :: {:ok, struct() | nil} | {:error, :unavailable}
  def fetch(run_id, org_id) do
    Automation.run_module()
    |> filter(id == ^run_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:org_id, :definition, :outcome, :inserted_at])
    # authz-scope: the engine's own read of the run it executes, in the organisation of its job
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, run} ->
        {:ok, run}

      {:error, reason} ->
        Samen.Observability.Failure.report(:run_record_fetch, org_id, reason)
        {:error, :unavailable}
    end
  end

  @doc """
  Begin the step a run has moved to: give it its lease, only while the stored row is still at this move and nobody has
  begun it. One caller gets `{:ok, run}` and may run the step's actions; the errors are those of `claim/1`.
  """
  @spec begin_step(struct(), DateTime.t()) :: {:ok, struct()} | {:error, :already_started | :unavailable}
  def begin_step(run, lease_until), do: compare_and_set(run, :begin_step, %{lease_until: lease_until})

  # The compare-and-set matched no row: the stored state is no longer the one this copy was read with.
  @doc false
  @spec stale?(term()) :: boolean()
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))
  def stale?(_other), do: false

  @doc """
  Finalize a run `:skipped` with a bounded reason (ADR-039 §8.1 reason set).
  No-op on `nil` (unwired engine).
  """
  @spec skip!(struct() | nil, atom()) :: :ok
  def skip!(nil, _reason), do: :ok

  def skip!(run, reason) do
    finalize(run, :skipped, [], reason)
  end

  @doc "Finalize a run `:succeeded` with the ordered per-action outcome list."
  @spec succeed!(struct() | nil, [map()]) :: :ok
  def succeed!(nil, _outcomes), do: :ok

  def succeed!(run, outcomes) do
    finalize(run, :succeeded, bounded_outcomes(outcomes), nil)
  end

  @doc """
  Finalize a run `:failed` with the outcome list gathered so far + the failing
  action's bounded `error_kind` (falls back to `:action_failed` when the
  underlying Reactor error shape can't be introspected — `Compile.run/2`
  deliberately does not commit to one shape, ADR-039 §5.1).
  """
  @spec fail!(struct() | nil, [map()], atom()) :: :ok
  def fail!(nil, _outcomes, _error_kind), do: :ok

  def fail!(run, outcomes, error_kind) do
    finalize(run, :failed, done(run.outcome) ++ bounded_outcomes(outcomes), error_kind || :action_failed)
  end

  # What the steps before this one did stays on the run.
  defp done(outcome) when is_list(outcome), do: outcome
  defp done(_none), do: []

  # A finalize that fails leaves the Run `:running` until `Samen.Automation.RunRecoveryWorker` ends it, so it is reported by
  # NAME, never swallowed: the operation, the run's org and the error/exception module names. Never the reason's value or an
  # exception message, which can carry the very data the outcome bounds exist to keep out.
  defp finalize(run, to, outcome, error_kind) do
    run
    |> Ash.Changeset.for_update(
      :finalize,
      %{to: to, outcome: outcome, error_kind: safe_error_kind(error_kind)},
      authorize?: false
    )
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Samen.Observability.Failure.report_write(:run_record_finalize, safe_org_id(run), reason)
        :ok
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:run_record_finalize, safe_org_id(run), e)
      :ok
  end

  @known_kind_names Enum.map(ErrorKind.all(), &Atom.to_string/1)

  @doc "The `error_kind` the Run row stores for any value an action answered (`Samen.Automation.ErrorKind.bound/1`). The one bound, shared with the worker's log line."
  @spec safe_error_kind(term()) :: atom() | nil
  defdelegate safe_error_kind(kind), to: ErrorKind, as: :bound

  # Outcomes must stay bounded (ids/enums/numbers only, ADR-039 §5.1) — the
  # PERSISTENCE boundary, so this is default-DENY (an explicit key ALLOWLIST),
  # not a blocklist. `Compile.run/2` deliberately does not commit to one error
  # shape (see Engine's failure extraction) — a caller could hand this a
  # list containing a raw Reactor/Exception STRUCT rather than the plain map
  # `ActionStep` normally produces. A struct is technically `is_map?/1` true,
  # so `plain_map?/1` additionally refuses anything carrying `__struct__` —
  # only a bare map survives, and only its known-bounded keys are kept. Never
  # `inspect/1` or `Exception.message/1` an unknown value into this column;
  # that is exactly the freeform-text leak `ActionStep.bounded/1` already
  # guards against for the success path (`meta`) — this is the same guard for
  # every OTHER path that can reach the log.
  @allowed_outcome_keys ~w(index kind status error_kind meta duration_ms)a
  @allowed_outcome_keys_str Enum.map(@allowed_outcome_keys, &Atom.to_string/1)

  @doc false
  @spec bounded_outcomes(term()) :: [map()]
  def bounded_outcomes(outcomes) when is_list(outcomes) do
    outcomes
    |> Enum.filter(&plain_map?/1)
    |> Enum.map(&Map.take(&1, @allowed_outcome_keys ++ @allowed_outcome_keys_str))
    |> Enum.map(&bound_outcome_kind/1)
    |> Enum.map(&bound_outcome_meta/1)
  end

  def bounded_outcomes(_), do: []

  # A host action may answer ANY term as its error kind (`{:upstream_rejected, "jane@example.test"}`). A tuple cannot be
  # encoded into the jsonb outcome (the whole finalize failed, leaving the run `:running` for good) and a string would
  # persist whatever value it carries: only an atom (developer-chosen) or a known kind name survives; the rest is the
  # same `:action_failed` the run's own `error_kind` column gets.
  defp bound_outcome_kind(outcome) do
    Enum.reduce(["error_kind", :error_kind], outcome, fn key, acc ->
      case acc do
        %{^key => kind} when is_atom(kind) -> acc
        %{^key => kind} when is_binary(kind) -> if kind in @known_kind_names, do: acc, else: Map.put(acc, key, :action_failed)
        %{^key => _other} -> Map.put(acc, key, :action_failed)
        _ -> acc
      end
    end)
  end

  # `meta` is the one outcome field a host action fills with its own terms (`ActionStep.bounded/1` only drops `:detail`).
  # The column is jsonb, so a tuple, a pid, a function or an invalid-UTF-8 binary made the whole finalize fail, leaving
  # the run `:running` for good. Only scalar values survive (a string, number, boolean, nil or atom, under an atom or
  # string key); everything else is dropped, and a `meta` that is not a map is dropped whole. That includes JSON-safe
  # NESTED values (a list of maps such as `search_records`' `hits`), which would have been stored: they go by policy,
  # not because they break the finalize. ADR-039 section 5.1 bounds an outcome to ids, enums and numbers, and nothing
  # reads a stored outcome's `meta` (undo uses the in-memory reactor value). Values that already were scalars are stored
  # unchanged.
  defp bound_outcome_meta(outcome) do
    Enum.reduce(["meta", :meta], outcome, fn key, acc ->
      case acc do
        %{^key => meta} when is_map(meta) and not is_struct(meta) -> Map.put(acc, key, scalar_meta(meta))
        %{^key => _other} -> Map.delete(acc, key)
        _ -> acc
      end
    end)
  end

  defp scalar_meta(meta) do
    for {k, v} <- meta, json_key?(k), json_scalar?(v), into: %{}, do: {k, v}
  end

  defp json_key?(k), do: is_atom(k) or (is_binary(k) and String.valid?(k))

  defp json_scalar?(v) when is_binary(v), do: String.valid?(v)
  defp json_scalar?(v), do: is_number(v) or is_boolean(v) or is_nil(v) or is_atom(v)

  defp plain_map?(%{__struct__: _}), do: false
  defp plain_map?(m) when is_map(m), do: true
  defp plain_map?(_), do: false

  defp trigger_atom(k) when k in ["resource_event", "schedule", "manual"], do: String.to_existing_atom(k)
  defp trigger_atom(k) when is_atom(k), do: k
  defp trigger_atom(_), do: :resource_event
end
