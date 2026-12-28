defmodule Samen.Automation.Notices do
  @moduledoc false
  # Tells people of an organisation that a workflow of theirs needs them, in the app: one notification for each person, with
  # framework copy and ids, never the workflow's name, a step's title or anything of a record.
  #
  #   * `tell_admins/2` - the admins, when the rate breaker stopped a workflow or its runs are held because its owner has left
  #     (ADR-039 §4.7, ADR-061 §6).
  #   * `ask/1` - the people who can take the decision a run waits for: the named person, or the holders of at least the named
  #     role. The inbox links the notification to the run. At most 500 people are told of one decision; everybody who can take
  #     it finds it under "My decisions".
  #
  # They are the active memberships of the resource the app names for `Samen.Identity.ActiveMember`. When that is a function, it
  # cannot be asked for a list, and the workflow's owner is told instead: of a decision only when they can take it. A notice never
  # fails what it is about: one that could not be sent is reported by name.

  use Gettext, backend: Samen.Gettext

  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.Decide
  alias Samen.Identity.ActiveMember
  alias Samen.Scope.Role

  @most_told 500

  @doc "Tell the admins of the workflow's organisation. `event` is `workflow_rate_tripped` or `workflow_owner_left`."
  @spec tell_admins(struct(), String.t()) :: :ok
  def tell_admins(workflow, event) do
    case holders(workflow.org_id, :admin) do
      {:ok, people} -> tell(people, workflow.org_id, workflow.id, event, %{})
      :no_list -> tell(List.wrap(workflow.owner_id), workflow.org_id, workflow.id, event, %{})
      {:error, :unavailable} -> :ok
    end
  end

  @doc """
  Tell the people who can take the decision `run` waits for. The run is read by `Samen.Automation.RunRecord.fetch/2`.
  `{:error, :unavailable}` when they could not be looked up; nobody has been told then.
  """
  @spec ask(struct()) :: :ok | {:error, :unavailable}
  def ask(run) do
    with {:ok, people} <- deciders(run), do: tell(people, run.org_id, run.workflow_id, Decide.kind(), %{"run_id" => to_string(run.id)})
  end

  defp deciders(%{assignee_id: id} = run) when not is_nil(id), do: only(id, run)

  defp deciders(%{assignee_role: role} = run) when not is_nil(role) do
    with :no_list <- holders(run.org_id, role), {:ok, owner} <- owner(run), do: only(owner, run)
  end

  defp deciders(_nobody_is_asked), do: {:ok, []}

  # The one person, when they can take it.
  defp only(nil, _run), do: {:ok, []}

  defp only(id, run) do
    # the run is read as that person, with the role of the membership
    with {:ok, scope} <- ActiveMember.resolve(to_string(id), to_string(run.org_id)), {:ok, _question} <- Decide.question(scope, run.id) do
      {:ok, [id]}
    else
      {:error, unknown} when unknown in [:unavailable, :approver_unresolvable] -> {:error, :unavailable}
      {:error, _cannot} -> {:ok, []}
    end
  end

  defp owner(run) do
    # authz-scope: the workflow of the run, in its organisation
    case Automation.workflow_module() |> Ash.Query.filter(id == ^run.workflow_id and org_id == ^run.org_id) |> Ash.read_one(authorize?: false) do
      {:ok, workflow} -> {:ok, workflow && workflow.owner_id}
      {:error, reason} -> unavailable(run.org_id, reason)
    end
  end

  # The active members with at least `role`.
  defp holders(org_id, role) do
    case ActiveMember.seam() do
      membership when is_atom(membership) and not is_nil(membership) ->
        roles = Enum.filter(Role.all(), &Role.at_least?(&1, role))

        membership
        |> Ash.Query.filter(org_id == ^org_id and role in ^roles and status == "active")
        |> Ash.Query.ensure_selected([:user_id])
        |> Ash.Query.sort(:id)
        |> Ash.Query.limit(@most_told)
        # authz-scope: the members of the workflow's own organisation
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, members} -> {:ok, members |> Enum.map(& &1.user_id) |> Enum.uniq()}
          {:error, reason} -> unavailable(org_id, reason)
        end

      _function_or_none ->
        :no_list
    end
  end

  defp unavailable(org_id, reason) do
    Samen.Observability.Failure.report(:automation_notice_people, org_id, reason)
    {:error, :unavailable}
  end

  defp words("workflow_rate_tripped"), do: gettext("A workflow was stopped because it started too many runs in a minute. An admin can start it again.")
  defp words("workflow_owner_left"), do: gettext("Runs of a workflow are held because its owner is no longer an active member. An admin can take it over.")
  defp words("workflow_decision"), do: gettext("A workflow waits for a decision that you can take.")

  defp tell(people, org_id, workflow_id, event, metadata) do
    for person <- people do
      result =
        Samen.Notifications.Engine.emit(
          %{
            org_id: org_id,
            recipient_id: person,
            event_type: event,
            channel: :in_app,
            rendered_body: fn -> words(event) end,
            subject_ref: "samen:workflow:#{workflow_id}",
            metadata: Map.put(metadata, "workflow_id", to_string(workflow_id))
          },
          opts()
        )

      with {:error, reason} when reason != :no_notification_module <- result,
           do: Samen.Observability.Failure.report_write(:automation_notice, org_id, reason)
    end

    :ok
  rescue
    e ->
      Samen.Observability.Failure.report_write(:automation_notice, org_id, e)
      :ok
  end

  defp opts do
    :samen_core
    |> Application.get_env(Samen.Notifications.Engine, [])
    |> Keyword.take([:notification_module, :preference_module, :repo, :broadcaster])
  end
end
