defmodule Samen.Web.Work.TaskForm do
  @moduledoc false
  # The fields of a task, for the form of a new one and of one that exists.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  alias Samen.Web.{Mount, OperatorFields}

  attr :form, :any, required: true
  attr :mount, :any, required: true
  attr :people, :any, default: {:ok, []}, doc: "what `Samen.Web.Work.People.options/2` answered; the field is left out when there are none"

  def fields(assigns) do
    {people, failed?} =
      case assigns.people do
        {:ok, people} -> {with_current(people, assigns.form[:owner_id].value), false}
        {:error, _} -> {[], true}
      end
    assigns = assign(assigns, people: people, people_failed?: failed?)

    ~H"""
    <.form_field field={@form[:title]} label={gettext("Title")} />
    <.form_field field={@form[:body]} label={gettext("Description")} type="textarea" rows="4" />
    <.form_field field={@form[:due_at]} label={gettext("Due")} type="datetime-local" in_zone />
    <.form_field :if={@people != []} field={@form[:owner_id]} label={gettext("Person")} type="select" prompt={gettext("Nobody")} options={@people} />
    <p :if={@people_failed?} id="task-people-failed" role="alert" style="color:var(--muted);font-size:12px">
      {gettext("The people could not be read right now, so the person of this task stays as it is.")}
    </p>
    <.form_field
      field={@form[:priority]}
      label={gettext("Priority")}
      type="select"
      options={[{gettext("low"), "low"}, {gettext("normal"), "normal"}, {gettext("high"), "high"}, {gettext("urgent"), "urgent"}]}
    />
    <OperatorFields.inputs resource={Mount.resource(@mount, Task)} form={@form} />
    """
  end

  # Somebody who has the task and is not in the list (they left, or the list is cut) stays chosen: saving must not take it from them.
  defp with_current([], _id), do: []
  defp with_current(people, id) when id in [nil, ""], do: people
  defp with_current(people, id), do: if(Enum.any?(people, &(elem(&1, 1) == id)), do: people, else: people ++ [{gettext("Somebody who is not in this list"), id}])

  # What the form sent: times in UTC, and of the operator's own fields those a person may write.
  def params(mount, params), do: mount |> Mount.resource(Task) |> OperatorFields.params(Samen.UI.Form.params(params))

  def create(mount, scope) do
    Mount.resource(mount, Task) |> AshPhoenix.Form.for_create(:create, scope: scope, context: Samen.OperatorFields.person_context()) |> to_form()
  end

  def update(task, scope) do
    task |> AshPhoenix.Form.for_update(:update, scope: scope, context: Samen.OperatorFields.person_context()) |> to_form()
  end
end
