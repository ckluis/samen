defmodule Samen.Web.Automation.Reads do
  @moduledoc false
  use Gettext, backend: Samen.Web.Gettext
  # The framework AUTOMATION (workflow) read/write layer for the tenant-plane builder
  # (ADR-039 §12 done-criterion 4; T118). Rides T39's engine substrate verbatim — this
  # module adds NO policy, NO evaluator, NO classification of its own.
  #
  # ## A3 read-bounding
  #
  # The list reads through `workflows_page/3`, built on `Samen.Web.Reads.page!/3`
  # (BOUNDED BY CONSTRUCTION); every lookup read carries an explicit `limit(1)`.
  #
  # ## Write side — the SAME governed actions T39 shipped, no elevation needed
  #
  # `Automation.Workflow`'s create/update/destroy policy is `OrgScope` + `RoleAtLeast :admin`, and every write runs with the
  # acting person's own scope. It goes through the `:create`/`:update` actions, so the kernel's checks judge every save,
  # whether it comes from the builder's form or from a posted payload that never touched the picker:
  # `Samen.Automation.NonPiiPredicates` (INV-1: condition keys and action interpolations are condition-eligible),
  # `Samen.Automation.SavedCheck` (each action's own `validate/2`) and `Samen.Automation.OwnerRule`.
  #
  # ## The owner
  #
  # A run acts as the workflow's owner, and a workflow without one does nothing. So a workflow that has no owner gets the
  # person who creates it, edits it or makes it active. An owner it has is never replaced here, and a pause names nobody.
  #
  # ## Pause/resume — the TENANT switch, not the operator kill-switch
  #
  # `toggle_pause/3` writes `status: :paused | :active` through the ordinary `:update`
  # action (ADR-039 §8.4: "Tenant pause — owner-controlled in the builder"). It never
  # touches `disabled_by_operator_at`/`disabled_reason` — those are the OPERATOR-only
  # columns T42's `Samen.Web.Operator.AutomationHealthLive` kill-switch writes (a
  # cross-org emergency stop, bypass-authorized, out of this task's scope per the
  # handoff's non-goals). Two independent switches, same as ADR-039 §8.4 documents;
  # this module owns exactly one of them.
  #
  # ## Manual "Run now" — the SAME dispatch pipeline, tagged `trigger_kind: :manual`
  #
  # `run_now/3` calls `Samen.Automation.trigger_manual/2` with EXPLICIT opts derived
  # from the mount (`workflow_module: Mount.resource(mount, Workflow)`, `repo:
  # mount.repo`) — opts win over host config (`Samen.Automation`'s own contract), so
  # this works on any host regardless of whether it has ALSO wired the global
  # `config :samen_core, Samen.Automation, ...` fallback. It enqueues the SAME
  # `Samen.Automation.DispatchWorker` job an event/schedule trigger would.
  #
  # ## Eligibility — the ONE oracle, never a second list
  #
  # `eligible_attributes/1` delegates to `Samen.Automation.NonPiiPredicates.eligible_names/1`
  # — the SAME classifier the write-time validation runs. A vault (`:token`) or
  # `:plaintext_pii` attribute of the target resource is structurally never returned
  # here, so the condition-key `<select>` never renders it as an option (INV-1's UI
  # half — the write-time refusal is the enforcement; this is the "don't even offer it"
  # posture the handoff names).

  require Ash.Query

  alias Samen.Automation.{Action, Emails, EventSources, NonPiiPredicates, Steps}
  alias Samen.Web.Automation.RunReads
  alias Samen.Web.{CurrentOrg, Mount, OperatorFields}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Members

  defp unavailable_copy, do: gettext("We couldn't load this workflow right now. Nothing was changed — try again.")

  @doc """
  Read ONE keyset page of the org's workflows — the `ListLive` reads contract
  (`(mount, scope, %ListState{}) -> %Page{}`), built on `Samen.Web.Reads.page!/3`
  (BOUNDED BY CONSTRUCTION). `webhook_secret` is `public?: false` on the resource
  itself (never selectable through a public read) — not re-excluded here, it simply
  cannot appear. On any read error the page is EMPTY (fail-honest, never a raise
  surfaced to the render).
  """
  def workflows_page(mount, scope, state) do
    Guard.page(:automation_workflows_page, scope, state, fn ->
      Mount.resource(mount, Workflow)
      |> Ash.Query.ensure_selected([
        :name,
        :status,
        :trigger_kind,
        :resource_key,
        :event,
        :schedule_cron,
        :schedule_time_zone,
        :next_fire_at,
        :conditions,
        :steps,
        :owner_id,
        :disabled_by_operator_at,
        :disabled_reason
      ])
      |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [:name, :resource_key], count: true)
    end)
  end

  @doc """
  Read ONE workflow by id for `scope` (bounded lookup): `{:ok, workflow}`, `{:error, :not_found}` for an
  absent, malformed-id or denied record, and `{:error, :unavailable}` ONLY when the read FAILED.
  """
  def get_workflow_result(mount, scope, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, workflow} <-
           Guard.run(:automation_get_workflow, scope, fn ->
             resource = Mount.resource(mount, Workflow)

             resource
             |> Ash.Query.ensure_selected(Enum.map(OperatorFields.fields(resource), & &1.name))
             |> Ash.Query.filter(id == ^uuid)
             |> Ash.Query.limit(1)
             |> Ash.read_one!(scope: scope)
           end) do
      if workflow, do: {:ok, workflow}, else: {:error, :not_found}
    else
      :error -> {:error, :not_found}
      {:error, :forbidden} -> {:error, :not_found}
      {:error, :unavailable} = unavailable -> unavailable
    end
  end

  @doc "`workflow` with the protected fields of the operator's own resolved for the plane of `scope`, for a page that shows them."
  @spec with_more_fields(Mount.t(), Samen.Scope.t(), struct()) :: struct()
  def with_more_fields(mount, scope, workflow) do
    case OperatorFields.fields(workflow.__struct__) do
      [] -> workflow
      _fields -> [workflow] |> Samen.Api.PiiResolution.resolve(workflow.__struct__, scope.actor, repo: mount.repo) |> hd()
    end
  end

  # A write that first reads the workflow: "not found" and "could not read" are different
  # answers (a failed read must not tell the user the workflow is gone).
  defp with_workflow(mount, scope, id, fun) do
    case get_workflow_result(mount, scope, id) do
      {:ok, workflow} -> fun.(workflow)
      {:error, :not_found} -> {:error, gettext("Workflow not found.")}
      {:error, :unavailable} -> {:error, unavailable_copy()}
    end
  end

  @doc """
  Author a NEW workflow through the sanctioned `:create` action. Without steps it has one
  step that does nothing; conditions and steps are added via `update_workflow/4` once the row exists (mirrors the flags targeting-
  rule editor's add-after-create shape). `org_id` defaults to the acting scope's org.
  `{:ok, workflow}` or `{:error, message}` (friendly, surfaces the NonPiiPredicates
  refusal verbatim when the caller forges a non-eligible key). The acting person owns it unless `attrs` names
  somebody else (the moduledoc's "The owner").
  """
  def create_workflow(mount, scope, attrs), do: mount |> create(scope, attrs, %{}) |> friendly()

  defp create(mount, scope, attrs, context) do
    attrs = attrs |> Map.put_new(:org_id, actor_org_id(scope)) |> owned(nil, scope)
    mount |> Mount.resource(Workflow) |> Ash.Changeset.for_create(:create, attrs, scope: scope, context: context) |> Ash.create()
  end

  @doc """
  Update an EXISTING workflow through the sanctioned `:update` action (the SAME
  action the pause/resume switch uses). `{:ok, workflow}` or `{:error, message}`.
  """
  def update_workflow(mount, scope, id, attrs) do
    with_workflow(mount, scope, id, fn workflow ->
      write(workflow, owned(attrs, workflow, scope), scope)
    end)
  end

  defp write(workflow, attrs, scope) do
    workflow
    |> Ash.Changeset.for_update(:update, attrs, scope: scope)
    |> Ash.update()
    |> friendly()
  end

  # The acting person, for a workflow that has no owner. An actor that is not a person (its id is no uuid) names nobody.
  defp owned(attrs, %{owner_id: owner_id}, _scope) when not is_nil(owner_id), do: attrs

  defp owned(attrs, _unowned, scope) do
    case Ecto.UUID.cast(actor_id(scope)) do
      {:ok, id} -> Map.put_new(attrs, :owner_id, id)
      :error -> attrs
    end
  end

  @doc """
  Flip the TENANT switch through the ordinary `:update` action: an active workflow is paused, a draft or a
  paused one becomes active. `{:ok, workflow}` or `{:error, message}`.
  """
  def toggle_pause(mount, scope, id) do
    with_workflow(mount, scope, id, fn
      %{status: :active} = wf -> write(wf, %{status: :paused}, scope)
      wf -> update_workflow(mount, scope, wf.id, %{status: :active})
    end)
  end

  @doc """
  Start a workflow again that was stopped for starting too many runs (the Workflow's `:rearm` action). One the operator
  stopped is refused. `{:ok, workflow}` or `{:error, message}`.
  """
  def rearm(mount, scope, id) do
    with_workflow(mount, scope, id, fn wf -> wf |> Ash.Changeset.for_update(:rearm, %{}, scope: scope) |> Ash.update() |> friendly() end)
  end

  @doc """
  Save what somebody edited: a new workflow for `id` `nil`, else the changed attributes of one that was opened at the version
  `based_on` (`Samen.Automation.UnchangedSince`). `{:error, :changed}` when somebody else saved it in the meantime and
  `{:error, :not_found}` when it is not there any more; nothing is written then. `{:error, {:fields, error}}` when `error` is about a field
  of the operator's own (`Samen.Web.OperatorFields.errors/2`). Otherwise as `update_workflow/4`. A person fills in the form, so a
  required field of the operator's own has to be there.
  """
  @spec save(Mount.t(), Samen.Scope.t(), String.t() | nil, map(), String.t() | nil) :: {:ok, struct()} | {:error, :changed | :not_found | {:fields, term()} | String.t()}
  def save(mount, scope, nil, attrs, _no_version), do: mount |> create(scope, attrs, Samen.OperatorFields.person_context()) |> saved(mount)

  def save(mount, scope, id, attrs, based_on) when is_binary(based_on) do
    case get_workflow_result(mount, scope, id) do
      {:ok, workflow} ->
        workflow
        |> Ash.Changeset.for_update(:update, attrs |> owned(workflow, scope) |> Map.put(:based_on, based_on), scope: scope, context: Samen.OperatorFields.person_context())
        |> Ash.update()
        |> saved(mount)

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :unavailable} ->
        {:error, unavailable_copy()}
    end
  end

  defp saved({:ok, workflow}, _mount), do: {:ok, workflow}

  defp saved({:error, error}, mount) do
    cond do
      names?(error, :based_on) -> {:error, :changed}
      OperatorFields.errors(Mount.resource(mount, Workflow), error) != [] -> {:error, {:fields, error}}
      true -> {:error, friendly_error(error)}
    end
  end

  defp names?(error, field), do: error |> flatten_errors() |> Enum.any?(&(Map.get(&1, :field) == field))

  @doc "How many runs of the workflow are under way. They finish as the workflow was when they began."
  @spec open_runs(String.t()) :: {:ok, non_neg_integer()} | {:error, :unavailable}
  def open_runs(id), do: Samen.Automation.Runs.count_open(id)

  @doc "The date and time fields of `resource_key` a step can wait for; of the fields a workflow may use at all."
  @spec date_attributes(String.t() | nil) :: [String.t()]
  def date_attributes(resource_key), do: Enum.filter(eligible_attributes(resource_key), &Steps.Validate.date?(&1, resource_key))

  @doc """
  Manually fire a workflow (the builder's "Run now") — `Samen.Automation.trigger_manual/2`
  with EXPLICIT `workflow_module`/`repo` opts derived from `mount` (opts win over host
  config, per `Samen.Automation`'s own contract — see moduledoc). Enqueues the SAME
  `DispatchWorker` pipeline an event/schedule trigger uses, tagged `trigger_kind:
  :manual`. A workflow whose run would be skipped is refused before anything is enqueued: `{:error, :draft | :paused |
  :operator_stopped}`. `{:ok, %{enqueued: true, ...}}` or `{:error, reason}` (fails CLOSED —
  `:no_automation_module` — when the host never wired the engine; never a silent
  no-op, per the fail-honest adapter contract).
  """
  def run_now(_mount, _org_id, %{disabled_by_operator_at: at}) when not is_nil(at), do: {:error, :operator_stopped}
  def run_now(_mount, _org_id, %{status: status}) when status in [:draft, :paused], do: {:error, status}

  def run_now(mount, org_id, %{id: id} = workflow) do
    start(mount, %{workflow_id: id, org_id: org_id, resource_key: workflow.resource_key, record_id: nil, subject_ref: "samen:workflow:#{id}:manual"}, [])
  end

  @doc """
  Start a workflow by hand on one record, as the acting person: a record they cannot read, or one of another organisation, is
  `{:error, :record_not_found}` and nothing is enqueued. The run keeps who started it. Otherwise as `run_now/3`.
  """
  def run_on(_mount, _scope, %{disabled_by_operator_at: at}, _record_id) when not is_nil(at), do: {:error, :operator_stopped}
  def run_on(_mount, _scope, %{status: status}, _record_id) when status in [:draft, :paused], do: {:error, status}

  def run_on(mount, scope, %{id: id} = workflow, record_id) when is_binary(record_id),
    do: start(mount, %{workflow_id: id, org_id: actor_org_id(scope), resource_key: workflow.resource_key, record_id: record_id}, scope: scope)

  defp start(mount, attrs, opts),
    do: Samen.Automation.trigger_manual(attrs, [workflow_module: Mount.resource(mount, Workflow), repo: mount.repo] ++ opts)

  @doc """
  The condition-eligible LOGICAL attribute names for `resource_key` — delegates to
  `Samen.Automation.NonPiiPredicates.eligible_names/1`, the ONE oracle (ADR-039 §4.4).
  Always a sorted list (never a bare `MapSet`, and never raises): `[]` for a blank/
  unresolvable `resource_key` (the honest "pick a resource_key first" empty state) —
  the SAME default-deny posture the write-time gate has, surfaced here as an empty
  picker rather than a crash.
  """
  @spec eligible_attributes(String.t() | nil) :: [String.t()]
  def eligible_attributes(resource_key) when is_binary(resource_key) and resource_key != "" do
    case NonPiiPredicates.eligible_names(resource_key) do
      {:ok, set} -> set |> MapSet.to_list() |> Enum.sort()
      {:error, _, _, _} -> []
    end
  end

  def eligible_attributes(_), do: []

  @doc """
  The action `kind` strings an author can choose — delegates to
  `Samen.Automation.Action.offered_kinds/0`, read LIVE from the registry; the editor never
  hardcodes a kind list.
  """
  @spec action_kinds() :: [String.t()]
  def action_kinds, do: Action.offered_kinds()

  @doc """
  What the lists of the editor offer that does not depend on the kind of record: the action kinds, the resources that send events, whether
  a decision can need two persons, and the active members of the organisation, whose names are resolved for the plane of `scope`.
  `pick_fields/2` adds the fields.
  """
  @spec pickers(Mount.t(), Samen.Scope.t()) :: map()
  def pickers(mount, scope) do
    {people, hint} =
      case Members.page_result(CurrentOrg.identity_mount(mount), scope) do
        {:ok, %{rows: rows, next: next}} -> {people(rows), if(next, do: gettext("The list has the first %{count} members.", count: length(rows)))}
        {:error, _reason} -> {[], gettext("The members could not be loaded right now. A role can be chosen.")}
      end

    %{kinds: action_kinds(), resources: event_resources(), two_persons?: Samen.Approvals.configured?(), people: people, people_hint: hint}
  end

  # As pairs for a list to choose from. A name that is masked is shown as the mask.
  defp people(rows) do
    for %{membership: %{status: "active"}, user: %{id: id} = user} <- rows, do: {RunReads.person(%{id => user}, id) || gettext("Somebody without a name"), "user:#{id}"}
  end

  @doc "`pickers/2` with the fields a workflow about `resource_key` may use, and those of them that hold a date."
  @spec pick_fields(map(), String.t() | nil) :: map()
  def pick_fields(%{resource_key: key} = pick, key), do: pick
  def pick_fields(pick, key), do: Map.merge(pick, %{resource_key: key, fields: eligible_attributes(key), dates: date_attributes(key)}) |> Map.merge(emails(key))

  # Whether the records are contacts a workflow can write to, and whether it can wait for their reply.
  defp emails(key) do
    # an email is not offered while the Outreach that would send it is off (`Samen.Suites`)
    mount = Emails.mount_of(key)
    contacts? = mount != nil and Samen.Suites.on?(mount.step_send)
    %{emails?: contacts?, replies?: contacts? and Emails.replies?()}
  end

  # The resources of the app whose records can start a workflow, by the names a workflow stores.
  defp event_resources do
    for domain <- Samen.Suites.on_domains(), resource <- Ash.Domain.Info.resources(domain), Enum.any?(["created", "updated", "destroyed"], &EventSources.sends?(resource, &1)), uniq: true, do: inspect(resource)
  end

  @doc "The acting scope's own actor id (bounded id, never a PII value)."
  def actor_id(%Samen.Scope{actor: %{id: id}}), do: id
  def actor_id(_), do: nil

  @doc "The acting scope's own actor org id."
  def actor_org_id(%Samen.Scope{actor: %{org_id: org_id}}), do: org_id
  def actor_org_id(_), do: nil

  # -- friendly errors -----------------------------------------------------------

  defp friendly({:ok, workflow}), do: {:ok, workflow}
  defp friendly({:error, error}), do: {:error, friendly_error(error)}

  @doc """
  A FRIENDLY, bounded message for a refused workflow write. Surfaces the kernel
  validation's own message verbatim (e.g. `NonPiiPredicates`' refusal names the
  attribute and the reason) — framework/validation copy only, never a field value.
  """
  def friendly_error(error) do
    error
    |> flatten_errors()
    |> Enum.find_value(fn e ->
      case e do
        %{message: msg} when is_binary(msg) and msg != "" -> interpolate(msg, Map.get(e, :vars) || [])
        _ -> nil
      end
    end) || gettext("Could not save this workflow change.")
  end

  defp flatten_errors(%{errors: errors}) when is_list(errors), do: Enum.flat_map(errors, &flatten_errors/1)
  defp flatten_errors(errors) when is_list(errors), do: Enum.flat_map(errors, &flatten_errors/1)
  defp flatten_errors(error), do: [error]

  defp interpolate(msg, vars) do
    Enum.reduce(vars, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end
end
