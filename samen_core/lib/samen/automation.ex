defmodule Samen.Automation do
  @moduledoc """
  Public API + host-wired seams for the E1 automation engine (ADR-039 §3.2). The
  kernel is mount-agnostic: the concrete `Workflow` resource + repo are host-owned
  modules resolved from config at runtime (the `Samen.Notifications.Engine`
  convention), never compiled in.

      config :samen_core, Samen.Automation,
        workflow_module: Demo.AutomationScope.Workflow,
        repo:            Demo.Repo,
        event_resources: [Demo.CRM.Company]

  `event_resources` names the resources whose events start and wake workflows (`Samen.Automation.EventSources`); none when it
  is not given.

  An app that lists the framework's suite (`Samen.Scopes.Automation` in `:host_domains`) names none of the modules: they are the
  suite's (`resource/2`), and a name from before the app moved to the suite means the suite's too.

  Every public entry accepts these as explicit opts (a test/caller override); opts win
  over config. When no `:workflow_module` is reachable the engine is **inert** (capture
  inserts nothing, dispatch finds nothing) rather than raising — automation is opt-in
  per host, exactly like the notifications engine's unwired posture. The public
  fire entrypoints, by contrast, fail CLOSED (`{:error, :no_automation_module}`) so a
  caller that explicitly asks to run an automation gets an honest failure, not a
  silent drop.

  ## Trigger taxonomy (ADR-039 §4.1)

    * `resource_event` — captured in-transaction by `Samen.Automation.EventCapture`.
    * `schedule` — the AshOban `:schedule_scan` trigger on the Workflow resource.
    * `manual` — `trigger_manual/4` (the builder's "Run now").
  """

  require Ash.Query

  alias Samen.Automation.{DispatchWorker, EventCapture}
  alias Samen.Suite.Names

  @doc "Resolve the host `Workflow` module (opts win over config); `nil` when unwired."
  @spec workflow_module(keyword()) :: module() | nil
  def workflow_module(opts \\ []), do: resource(opt(opts, :workflow_module), :workflow)

  @doc "Resolve the host repo (opts win over config); without one, the repo of the `Workflow` module."
  @spec repo(keyword()) :: module() | nil
  def repo(opts \\ []), do: opt(opts, :repo) || repo_of(workflow_module(opts))

  @doc """
  Resolve the host `Run` module (opts win over config); `nil` when unwired
  (ADR-039 §8.1; T42). `Samen.Automation.RunRecord`/`Health`/`Breaker` degrade
  to no-ops when this is unset — observability is opt-in per host, exactly
  like the engine itself.
  """
  @spec run_module(keyword()) :: module() | nil
  def run_module(opts \\ []), do: resource(opt(opts, :run_module), :run)

  @doc "The host's materialized `Automation.Transition` resource, the history of the runs (ADR-061 §6), or `nil`."
  @spec transition_module(keyword()) :: module() | nil
  def transition_module(opts \\ []), do: resource(opt(opts, :transition_module), :transition)

  @doc "The configured loop depth cap (ADR-039 §4.7 guard 2). Default 3."
  @spec max_depth() :: non_neg_integer()
  def max_depth, do: Application.get_env(:samen_core, :automation_max_depth, 3)

  @doc """
  Fire a workflow **manually** against a chosen subject (the builder "Run now"; also
  the test-run affordance). Enqueues the same pipeline as an event trigger, tagged
  `trigger_kind: :manual`. Fails closed when the engine is unwired.

  `record_id` names the record the workflow runs on. It is looked up before anything is enqueued: in the workflow's
  organisation, and with `scope:` in `opts` as that person, who is kept on the run as the one who started it (`started_by`).
  `{:error, reason}`:

    * `:record_not_found` - no such record there, or one the person may not read.
    * `:wrong_resource` - `resource_key` is not the workflow's.
    * `:workflow_not_found` - the organisation has no such workflow.
    * `:unavailable` - that could not be read.
    * `:suite_off` - Automation is off (`Samen.Suites`).

  Without `record_id` the run has no record. `subject_ref` is an object ref (`"samen:<key>:<id>"`); that of the record when it
  is not given.
  """
  @spec trigger_manual(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def trigger_manual(%{workflow_id: _, org_id: _} = attrs, opts \\ []) do
    with :ok <- if(Samen.Suites.on?(:automation), do: :ok, else: {:error, :suite_off}),
         {:ok, record} <- if(workflow_module(opts), do: record_to_run_on(attrs, opts), else: {:error, :no_automation_module}) do
      attrs = Map.merge(attrs, record)

      envelope =
        %{
          "org_id" => attrs.org_id,
          "workflow_id" => attrs.workflow_id,
          "resource_key" => Map.get(attrs, :resource_key),
          "record_id" => Map.get(attrs, :record_id),
          "subject_ref" => Map.get(attrs, :subject_ref),
          "event" => "manual",
          "trigger_kind" => "manual",
          "changed" => [],
          "event_id" => Map.get(attrs, :event_id, Ecto.UUID.generate()),
          "started_by" => person(opts[:scope]),
          "at" => to_string(DateTime.utc_now()),
          "depth" => 0,
          "chain" => []
        }

      case Oban.insert(DispatchWorker.new(envelope)) do
        {:ok, job} -> {:ok, %{enqueued: true, job_id: job.id, event_id: envelope["event_id"]}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp record_to_run_on(%{record_id: id} = attrs, opts) when not is_nil(id) do
    with {:ok, workflow} <- one(workflow_module(opts), attrs.workflow_id, attrs.org_id, nil, :workflow_not_found),
         resource_key = attrs[:resource_key] || workflow.resource_key,
         {:ok, resource} <- resource_of(workflow, resource_key),
         {:ok, record} <- one(resource, id, attrs.org_id, opts[:scope], :record_not_found) do
      ref = "samen:#{resource |> Module.split() |> List.last() |> String.downcase()}:#{record.id}"
      {:ok, %{record_id: record.id, resource_key: resource_key, subject_ref: attrs[:subject_ref] || ref}}
    end
  end

  defp record_to_run_on(_no_record, _opts), do: {:ok, %{}}

  # The organisation's own row, read as the person when there is one.
  defp one(resource, id, org_id, scope, not_there) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         query = Ash.Query.filter(resource, id == ^id and org_id == ^org_id),
         {:ok, %{} = row} <- if(scope, do: Ash.read_one(query, scope: scope), else: Ash.read_one(query, authorize?: false)) do
      {:ok, row}
    else
      {:error, reason} when not is_struct(reason, Ash.Error.Forbidden) ->
        Samen.Observability.Failure.report(:automation_manual_start, org_id, reason)
        {:error, :unavailable}

      _none_or_forbidden ->
        {:error, not_there}
    end
  end

  # A workflow that names no resource runs on any record; one that does, on its own. A name may be a former one.
  defp resource_of(%{resource_key: own}, resource_key) do
    with {:ok, resource} <- Names.resolve(resource_key), true <- is_nil(own) or Names.resolve(own) == {:ok, resource} do
      {:ok, resource}
    else
      _other -> {:error, :wrong_resource}
    end
  end

  # An actor whose id is no uuid is not a person.
  defp person(%{actor: %{id: id}}), do: with(:error <- Ecto.UUID.cast(id), do: nil) |> then(&(&1 && elem(&1, 1)))
  defp person(_nobody), do: nil

  @doc """
  Build the non-PII resource-event envelope (ADR-039 §4.2) for a committed write.
  Exposed for `Samen.Automation.EventCapture` and for direct testing of the envelope
  shape (the §11 "ids/names only, no values" assertion). Carries attribute NAMES
  (catalog metadata), never attribute VALUES.
  """
  @spec event_envelope(map()) :: map()
  def event_envelope(fields), do: EventCapture.envelope(fields)

  # ---------------------------------------------------------------------------

  @doc """
  The module the engine uses for `role` (`:workflow`, `:run`, `:transition`, `:reminder`, `:escalation`): the `configured` one, under the
  name it has now, or the one of the listed suite. `nil` when there is neither, and when the app's config names a workflow of its own:
  its runs are never written to the tables of the suite.
  """
  @spec resource(module() | nil, atom()) :: module() | nil
  def resource(nil, role) do
    own = config()[:workflow_module]

    with {suite, prefixes} when is_map_key(prefixes, role) <- suite(),
         true <- own == nil or Names.current(own) == Names.resource_module(suite, :workflow) do
      Names.resource_module(suite, role)
    else
      _ -> nil
    end
  end

  def resource(configured, _role), do: Names.current(configured)

  defp suite do
    Enum.find_value(Names.suites(), fn suite ->
      with %{prefixes: %{workflow: _, transition: _} = prefixes} <- suite.__samen_suite__(), do: {suite, prefixes}, else: (_ -> nil)
    end)
  end

  @doc false
  def repo_of(nil), do: nil

  def repo_of(resource) do
    AshPostgres.DataLayer.Info.repo(resource)
  rescue
    e ->
      Samen.Observability.Failure.report(:automation_res_repo, nil, e)
      nil
  end

  defp opt(opts, key) do
    Keyword.get(opts, key) || Keyword.get(config(), key)
  end

  defp config, do: Application.get_env(:samen_core, __MODULE__, [])
end
