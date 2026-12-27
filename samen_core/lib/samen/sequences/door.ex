defmodule Samen.Sequences.Door do
  @moduledoc """
  How a member enrolls a contact in a workflow that sends emails (ADR-061 §9). An admin starts any workflow by hand; a member starts one that
  an admin has opened to them.

  The door is a row of `Outreach.Sequence` that names the workflow (`workflow_id`). A sequence that was converted has one
  (`Samen.Sequences.Convert`), and `open/2` makes one for any other workflow about contacts. It is open while the row is `:active`; `close/2`
  archives it. The row itself sends nothing.

  This module is also the body of the row's `:enroll_person` action, which starts the run: the run is of the workflow as it is now, and names
  the person who enrolled the contact. It is refused while the contact is still in the sequence the workflow was made of, or in an open run of it.
  """
  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.{Definition, Emails, Runs, Steps}
  alias Samen.Sequences.Mount

  @refusals %{
    no_workflow: "no workflow sends the emails of this sequence",
    closed: "an admin has not opened this sequence",
    stopped: "the workflow of this sequence is not active",
    already_enrolled: "this contact is enrolled already",
    record_not_found: "this is not a contact of the organization"
  }

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn changeset, sequence ->
      person_id = Ash.Changeset.get_argument(changeset, :person_id)

      case enroll(sequence, person_id, context.actor) do
        :ok ->
          {:ok, sequence}

        {:error, reason} ->
          message = @refusals[reason] || "the contact could not be enrolled now; nothing was started"
          {:error, Ash.Error.Changes.InvalidArgument.exception(field: :person_id, message: message)}
      end
    end)
  end

  defp enroll(sequence, person_id, actor) do
    # as it is stored now: a page that is still open may hold the row from before an admin closed the door
    %{org_id: org_id} = sequence = Ash.load!(sequence, [:org_id, :status, :workflow_id], reuse_values?: false, authorize?: false)
    mount = Mount.of(sequence.__struct__)

    with :ok <- if(sequence.workflow_id, do: :ok, else: {:error, :no_workflow}),
         :ok <- if(sequence.status == :active, do: :ok, else: {:error, :closed}),
         {:ok, workflow} <- running(sequence.workflow_id, org_id),
         {:ok, false} <- Emails.enrolled?(mount, org_id, workflow.id, person_id),
         {:ok, false} <- open_run?(workflow, person_id),
         attrs = %{workflow_id: workflow.id, org_id: org_id, resource_key: workflow.resource_key, record_id: person_id},
         {:ok, _queued} <- Automation.trigger_manual(attrs, scope: actor && %Samen.Scope{actor: actor}) do
      :ok
    else
      {:ok, true} -> {:error, :already_enrolled}
      {:error, _reason} = error -> error
    end
  end

  # the run is made by Automation, so nobody is enrolled while that suite is off (`Samen.Suites`)
  defp running(workflow_id, org_id), do: if(Samen.Suites.on?(:automation), do: active(workflow_id, org_id), else: {:error, :stopped})

  defp active(workflow_id, org_id) do
    # authz-scope: the workflow an admin opened to the members, in the organization of the row the person may read
    case Automation.workflow_module() |> Ash.Query.filter(id == ^workflow_id and org_id == ^org_id) |> Ash.read_one(authorize?: false) do
      {:ok, %{status: :active, disabled_by_operator_at: nil} = workflow} -> {:ok, workflow}
      {:ok, _gone_or_stopped} -> {:error, :stopped}
      {:error, reason} -> unavailable(org_id, reason)
    end
  end

  defp open_run?(workflow, person_id) do
    # authz-scope: whether one run is open, by its key; no row leaves this module
    case Automation.run_module() |> Ash.Query.filter(open_key == ^Runs.open_key(workflow.id, person_id)) |> Ash.exists(authorize?: false) do
      {:ok, open?} -> {:ok, open?}
      {:error, reason} -> unavailable(nil, reason)
    end
  end

  defp unavailable(org_id, reason) do
    Samen.Observability.Failure.report(:sequence_door, org_id, reason)
    {:error, :unavailable}
  end

  # ── an admin ────────────────────────────────────────────────────────────────────────────────────────────────────

  @doc "Whether members may enroll contacts in `workflow`: `:open`, `:closed`, or `:none` for a workflow members cannot be let into."
  @spec state(struct()) :: {:ok, :open | :closed | :none} | {:error, :unavailable}
  def state(workflow) do
    case mount(workflow) do
      nil -> {:ok, :none}
      mount -> with({:ok, row} <- row(mount, workflow), do: {:ok, if(row && row.status == :active, do: :open, else: :closed)})
    end
  end

  @doc "Let the members enroll contacts. The person of `scope` needs the rights to write a sequence, which an admin has."
  @spec open(Samen.Scope.t(), struct()) :: :ok | {:error, :not_possible | :forbidden | :unavailable}
  def open(scope, workflow), do: set(scope, workflow, :active)

  @doc "Let only admins start the workflow. Runs that are open go on."
  @spec close(Samen.Scope.t(), struct()) :: :ok | {:error, :not_possible | :forbidden | :unavailable}
  def close(scope, workflow), do: set(scope, workflow, :archived)

  defp set(scope, workflow, status) do
    with {:mount, %{repo: repo} = mount} <- {:mount, mount(workflow)}, {:ok, row} <- row(mount, workflow) do
      repo.transaction(fn ->
        with {:error, reason} <- write(scope, mount, workflow, row, status), do: repo.rollback(reason)
      end)
      |> case do
        {:ok, _written} -> :ok
        {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
        {:error, reason} -> unavailable(nil, reason)
      end
    else
      {:mount, nil} -> {:error, :not_possible}
      {:error, :unavailable} = error -> error
    end
  end

  defp write(_scope, _mount, _workflow, nil, :archived), do: {:ok, nil}

  defp write(scope, mount, workflow, nil, :active) do
    attrs = %{org_id: scope.actor.org_id, name: workflow.name, status: :active, steps: []}
    with {:ok, row} <- mount.sequence |> Ash.Changeset.for_create(:create, attrs, scope: scope) |> Ash.create(), do: hand_over(row, workflow.id)
  end

  defp write(scope, _mount, workflow, row, status),
    do: row |> Ash.Changeset.for_update(:update, %{name: workflow.name, status: status}, scope: scope) |> Ash.update()

  @doc false
  @spec hand_over(struct(), String.t()) :: {:ok, struct()} | {:error, term()}
  def hand_over(row, workflow_id), do: row |> Ash.Changeset.for_update(:hand_over, %{workflow_id: workflow_id}, authorize?: false) |> Ash.update()

  # Only a workflow a person starts, with emails in it, is one to enroll somebody in.
  defp mount(%{trigger_kind: :manual} = workflow) do
    with {:ok, steps} <- Steps.of_workflow(workflow), true <- Steps.sends_email?(steps), do: Emails.mount_of(Definition.flat(workflow)["resource_key"]), else: (_none -> nil)
  end

  defp mount(_starts_by_itself), do: nil

  defp row(mount, workflow) do
    {:ok, mount.repo.one(from(s in mount.sequence, where: s.workflow_id == ^workflow.id))}
  rescue
    e -> unavailable(nil, e)
  end
end
