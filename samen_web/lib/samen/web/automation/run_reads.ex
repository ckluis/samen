defmodule Samen.Web.Automation.RunReads do
  @moduledoc false
  # What the run pages read (ADR-061 §6): the runs of the organisation, one run with its history, and the decisions that wait for
  # the person who asks. Every read is that person's own (`scope:`).
  #
  # ## A run is seen with its workflow
  #
  # A run is listed, and shown, only to somebody who can read its workflow: the list asks the database for the workflow under the
  # same scope, so a run of another organisation's workflow or of one that was deleted is not there. One run answers
  # `{:error, :not_found}` then, as for an id that does not exist.
  #
  # ## Protected fields
  #
  # A decision's note is a vault field. It leaves this module only through `Samen.Api.PiiResolution`: clear for the organisation,
  # `••••` on the operator plane. The record of a run is a card of `Samen.Web.ObjectRef`, and a person's name is read by
  # the Identity resource, both by the same rule. A webhook's address is never here: a pinned definition holds its host.

  require Ash.Expr
  require Ash.Query

  alias Samen.Automation.{Advance, Decide, Emails, Envelope, Steps}
  alias Samen.Suite.Names
  alias Samen.Web.{CurrentOrg, Mount, ObjectRef, OperatorFields, Page}
  alias Samen.Web.Automation.Reads
  alias Samen.Web.ObjectRef.FieldValue
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Profile

  # A run makes at most 200 moves, and one more when it is cancelled.
  @most_moves 201

  @run_fields [:org_id, :workflow_id, :state, :trigger_kind, :subject_ref, :current_step, :step_seq, :wake_at, :held_at, :started_by] ++
                [:assignee_id, :assignee_role, :wait_event, :error_kind, :definition, :outcome, :started_at, :finished_at, :inserted_at]

  @typedoc "A row of a list: the run and its workflow."
  @type row :: %{id: String.t(), run: struct(), workflow: struct()}

  @doc "Whether the app has the run log these pages show."
  @spec configured?(Mount.t()) :: boolean()
  def configured?(mount), do: Enum.all?([Mount.resource(mount, Run), Mount.resource(mount, Transition)], &Code.ensure_loaded?/1)

  @doc """
  The mount under which `runs_page/3` lists the runs of one workflow. An id that is none lists nothing.
  """
  @spec of_workflow(Mount.t(), String.t() | nil) :: Mount.t()
  def of_workflow(mount, nil), do: mount
  def of_workflow(mount, workflow_id), do: %{mount | labels: Map.put(mount.labels || %{}, :runs_of_workflow, workflow_id)}

  @doc "One page of the organisation's runs (`Samen.Web.ListLive`). The filter is a part of the workflow's name or of a state."
  @spec runs_page(Mount.t(), Samen.Scope.t(), Samen.Web.ListState.t()) :: Page.t()
  def runs_page(mount, scope, state) do
    page(:automation_runs_page, mount, scope, state, fn query ->
      case Mount.label(mount, :runs_of_workflow, nil) do
        nil -> query
        id -> with({:ok, id} <- Ecto.UUID.cast(id), do: Ash.Query.filter(query, workflow_id == ^id), else: (_ -> Ash.Query.filter(query, false)))
      end
    end)
  end

  @doc "One page of the runs that wait for a decision the person of `scope` can take: they are named, or hold at least the named role."
  @spec decisions_page(Mount.t(), Samen.Scope.t(), Samen.Web.ListState.t()) :: Page.t()
  def decisions_page(mount, scope, state) do
    page(:automation_decisions_page, mount, scope, state, fn query ->
      roles = Decide.answers_to(scope.actor[:role])

      case Ecto.UUID.cast(scope.actor[:id]) do
        {:ok, me} -> Ash.Query.filter(query, state == :waiting and (assignee_id == ^me or assignee_role in ^roles))
        # The operator plane and the development posture name nobody who could decide.
        :error -> Ash.Query.filter(query, false)
      end
    end)
  end

  defp page(name, mount, scope, state, narrow) do
    Guard.page(name, scope, state, fn ->
      workflow = Mount.resource(mount, Workflow)
      typed = state.filter |> to_string() |> String.trim() |> String.downcase()
      states = Enum.filter(Advance.states(), &String.contains?(to_string(&1), typed))

      page =
        mount
        |> Mount.resource(Run)
        |> Ash.Query.new()
        |> narrow.()
        |> Ash.Query.filter(^of_workflow_where(workflow, Ash.Expr.expr(id == parent(workflow_id))))
        |> then(fn query ->
          named = of_workflow_where(workflow, Ash.Expr.expr(id == parent(workflow_id) and contains(string_downcase(name), ^typed)))
          if typed == "", do: query, else: Ash.Query.filter(query, state in ^states or ^named)
        end)
        |> Ash.Query.ensure_selected(@run_fields)
        |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [], count: true)

      ids = page.items |> Enum.map(& &1.workflow_id) |> Enum.uniq()
      workflows = workflow |> Ash.Query.filter(id in ^ids) |> Ash.Query.limit(max(length(ids), 1)) |> Ash.read!(scope: scope) |> Map.new(&{&1.id, &1})
      %{page | items: for(run <- page.items, wf = workflows[run.workflow_id], do: %{id: run.id, run: run, workflow: wf})}
    end)
  end

  # `exists(Workflow, ...)` for a workflow resource known at run time. Ash reads that resource as the person who asks.
  defp of_workflow_where(workflow, where), do: %Ash.Query.Exists{path: [], resource: workflow, expr: where, related?: false}

  @doc "One run and its workflow: `{:error, :not_found}` for a run that is not there for the person of `scope`."
  @spec get(Mount.t(), Samen.Scope.t(), term()) :: {:ok, row()} | {:error, :not_found | :unavailable}
  def get(mount, scope, id) do
    with {:ok, uuid} <- Guard.cast_id(id),
         {:ok, [run]} <-
           Guard.run(:automation_get_run, scope, fn ->
             run = Mount.resource(mount, Run)
             fields = @run_fields ++ Enum.map(OperatorFields.fields(run), & &1.name)
             run |> Ash.Query.filter(id == ^uuid) |> Ash.Query.limit(1) |> Ash.Query.ensure_selected(fields) |> Ash.read!(scope: scope)
           end),
         {:ok, workflow} <- Reads.get_workflow_result(mount, scope, run.workflow_id) do
      {:ok, %{id: run.id, run: run, workflow: workflow}}
    else
      {:error, :unavailable} = error -> error
      _not_there -> {:error, :not_found}
    end
  end

  @doc "The moves of a run, oldest first, with the note of a decision resolved for the plane of `scope`."
  @spec history(Mount.t(), Samen.Scope.t(), struct()) :: Guard.result([struct()])
  def history(mount, scope, run) do
    transition = Mount.resource(mount, Transition)

    Guard.run(:automation_run_history, scope, fn ->
      transition
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(:seq)
      |> Ash.Query.limit(@most_moves)
      |> Ash.Query.ensure_selected([:org_id, :note, :inserted_at])
      |> Ash.read!(scope: scope)
      |> Samen.Api.PiiResolution.resolve(transition, scope.actor, repo: mount.repo)
    end)
  end

  @doc "The emails of a run, in the order of its moves: `visit` is the number of the move that led to the step. `[]` for a run that writes to nobody."
  @spec emails(Mount.t(), Samen.Scope.t(), struct()) :: Guard.result([struct()])
  def emails(_mount, scope, run) do
    with true <- Steps.sends_email?(steps(run)), %{step_send: step_send} <- Emails.mount_of(run.definition["resource_key"]) do
      Guard.run(:automation_run_emails, scope, fn ->
        step_send
        |> Ash.Query.filter(run_id == ^run.id)
        |> Ash.Query.sort(:visit)
        |> Ash.Query.limit(@most_moves)
        |> Ash.Query.ensure_selected([:visit, :status, :reason, :sent_at])
        |> Ash.read!(scope: scope)
      end)
    else
      _no_emails -> {:ok, []}
    end
  end

  @doc "The people of `ids`, by id, as the Identity resource answers for the plane of `scope`. One who cannot be read is not there."
  @spec people(Mount.t(), Samen.Scope.t(), [term()]) :: %{optional(String.t()) => struct()}
  def people(mount, scope, ids) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        idmount = CurrentOrg.identity_mount(mount)

        :automation_run_people
        |> Guard.run(scope, fn ->
          user = Mount.resource(idmount, User)

          user
          |> Ash.Query.filter(id in ^ids)
          |> Ash.Query.ensure_selected([:id, :org_id, :full_name, :emails])
          |> Ash.Query.limit(length(ids))
          |> Ash.read!(scope: scope)
          |> Samen.Api.PiiResolution.resolve(user, scope.actor, repo: idmount.repo)
          |> Map.new(&{&1.id, &1})
        end)
        |> Guard.value(%{})
    end
  end

  @doc """
  How one of `people/3` reads on the page: the name, else the email address, since somebody who was invited may have no name yet.
  Both are protected and come resolved, so the operator plane shows `••••`. `nil` for a person who is not there.
  """
  @spec person(%{optional(String.t()) => struct()}, term()) :: String.t() | struct() | nil
  def person(people, id) do
    with %{emails: emails} = user <- people[id], do: Profile.display_name(user) || FieldValue.email(emails)
  end

  @doc "The card of the record the run is about, or `nil` when it has none. An unreadable one is the inert card."
  @spec card(Mount.t(), Samen.Scope.t(), struct()) :: ObjectRef.Card.t() | {:error, term()} | nil
  def card(mount, scope, run) do
    with %{"record_id" => id, "resource_key" => key} when is_binary(id) <- Envelope.of_run(run) do
      case Names.resolve(key) do
        {:ok, resource} -> with {:ok, card} <- ObjectRef.resolve_string(mount, scope, ObjectRef.ref_for(resource, id)), do: card
        :error -> {:error, :unknown_key}
      end
    else
      _no_record -> nil
    end
  end

  @doc "The steps the run follows, which are those of its pinned definition; `[]` when it holds none."
  @spec steps(struct()) :: [map()]
  def steps(run) do
    case Steps.of_definition(run.definition) do
      {:ok, steps} -> steps
      {:error, :invalid_definition} -> []
    end
  end
end
