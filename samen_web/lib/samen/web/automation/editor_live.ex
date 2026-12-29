defmodule Samen.Web.Automation.EditorLive do
  @moduledoc """
  The one editor of a workflow - `/automation/new` and `/automation/edit/:id` (ADR-061 §6): its trigger, its conditions, and a column of
  step cards, each with what it does and where it goes next.

  ## One form, saved when the person says so

  The page is one form over a `Samen.Web.Automation.Draft`. A workflow that is half changed is rarely one a run could follow, so
  nothing is written before "Save". After a lost connection the browser sends the form again and the draft is back.

  ## Who may

  An admin. Every event asks `Samen.Web.TenantActor.admin?/1` for the role the person has then, before it reads or changes anything, and the
  save runs with their own scope. Somebody else, and somebody whose role is lost while the page is open, sees no form.

  ## Two people at once

  A save says which version it started from. When somebody else saved in the meantime nothing is written, the draft stays on the page,
  and the page says what the other person changed. The person then loads that version, or saves theirs over it.

  ## Who may enroll contacts

  A workflow a person starts, with emails in it, has a switch: whether members may enroll contacts in it (`Samen.Sequences.Door`). It is about
  the workflow as it is stored, and is no part of the form.

  ## The operator's own fields

  A field the operator of the app added to workflows (`Samen.Web.OperatorFields`) is part of the form when a person may fill it in, and
  "More fields" below the form shows all of them as they are stored. They are not the workflow a run follows, so the version of a
  workflow does not change with them, and of two people who change the same one the last is kept. A save writes only those that were changed.

  ## What the page never shows

  The stored address of a webhook, the stored settings of a kind the app registered, and the name of a field a workflow may not use.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Automation.EditorCard, only: [conditions: 1, field: 1, here: 1, step: 1]
  import Samen.Web.Automation.Live, only: [assign_mount: 2, automation_sidebar: 1, editor_path: 3, list_path: 2, runs_path: 3]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Phoenix.LiveView.JS
  alias Samen.Sequences.Door
  alias Samen.Catalog.Meaning
  alias Samen.TimeZones
  alias Samen.Web.Automation.{Draft, EditorCard, Problems, Reads}
  alias Samen.Web.{CurrentOrg, LoadOnce, Mount, OperatorFields, TenantActor}
  alias Samen.Web.Reads.Guard
  require TenantActor

  @events ~w(change save save_over load_theirs add_step remove_step move_step add_row remove_row open_door close_door)
  defp triggers, do: [{gettext("Something happens to a record"), "resource_event"}, {gettext("At fixed times"), "schedule"}, {gettext("Somebody starts it by hand"), "manual"}]
  defp happens, do: [{gettext("Anything"), ""}, {gettext("It is created"), "created"}, {gettext("It is changed"), "updated"}, {gettext("It is deleted"), "destroyed"}]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, LoadOnce.mounted(socket, session, {org_id, params["id"]}, &load(&1, org_id, params["id"]))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(return_to: return_path(uri)) |> LoadOnce.params({org_id, params["id"]}, &load(&1, org_id, params["id"]))}
  end

  @doc false
  def load(socket, nil, id) do
    socket
    |> empty(nil, id)
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), acting_scope: nil, actor_state: :ok, can_admin: false)
  end

  def load(socket, org_id, id) do
    before = socket.assigns[:draft] && {socket.assigns.org_id, socket.assigns.workflow_id}

    case TenantActor.assign_actor(socket, org_id) do
      {:refused, socket} -> empty(socket, org_id, id)
      {:ok, %{assigns: %{can_admin: false}} = socket} -> empty(socket, org_id, id)
      # The page went to the address of the workflow it has just saved; what it holds is that workflow.
      {:ok, socket} when before == {org_id, id} -> socket
      {:ok, socket} -> socket |> empty(org_id, id) |> open(nil)
    end
  end

  defp empty(socket, org_id, id) do
    socket
    |> assign_new(:return_to, fn -> nil end)
    |> assign_new(:turn, fn -> 0 end)
    |> assign(no_org: false, org_id: org_id, workflow_id: id, found: :ok, workflow: nil, draft: nil, opened: nil, based_on: nil, own: [], dropped: [], lost: false, more: %{}, more_error: nil)
    |> assign(said: nil, here: nil, problems: [], checked: false, theirs: nil, open_runs: {:ok, 0}, door: {:ok, :none}, pick: nil)
  end

  # Read the workflow and begin a draft of it. `said` is what the page then says at the top.
  defp open(%{assigns: %{workflow_id: nil}} = socket, said), do: begin(socket, nil, said)

  defp open(%{assigns: %{samen_mount: mount, acting_scope: scope, workflow_id: id}} = socket, said) do
    case Reads.get_workflow_result(mount, scope, id) do
      {:ok, workflow} -> begin(socket, Reads.with_more_fields(mount, scope, workflow), said)
      {:error, reason} -> assign(socket, found: reason, workflow: nil, draft: nil, opened: nil)
    end
  end

  defp begin(socket, workflow, said) do
    {draft, opened} = Draft.open(workflow)

    socket
    |> assign(found: :ok, workflow: workflow, opened: opened, based_on: opened.version, own: [opened.version | socket.assigns.own])
    |> assign(more: %{}, more_error: nil)
    |> assign(theirs: nil, lost: false, checked: false, problems: [], open_runs: if(workflow, do: Reads.open_runs(workflow.id), else: {:ok, 0}), door: if(workflow, do: Door.state(workflow), else: {:ok, :none}))
    |> put_draft(draft)
    |> say(said)
  end

  defp put_draft(socket, draft) do
    %{samen_mount: mount, acting_scope: scope, opened: opened, checked: checked} = socket.assigns
    pick = (socket.assigns.pick || Reads.pickers(mount, scope)) |> Reads.pick_fields(draft["resource_key"])
    assign(socket, draft: draft, pick: pick, here: nil, problems: if(checked, do: problems(draft, opened, nil), else: []))
  end

  defp say(socket, said), do: assign(socket, said: said && {socket.assigns.turn + 1, elem(said, 0), elem(said, 1)}, turn: socket.assigns.turn + 1)
  defp point(socket, where, text), do: assign(socket, here: {where, {socket.assigns.turn + 1, text}}, said: nil, turn: socket.assigns.turn + 1)

  @doc false
  def actor_regained(%{assigns: %{org_id: org_id, workflow_id: id}} = socket), do: load(socket, org_id, id)

  @doc false
  def actor_lost(%{assigns: %{org_id: org_id, workflow_id: id}} = socket), do: empty(socket, org_id, id)

  @doc false
  # The draft was made with the role the person had. Somebody who is still an admin goes on with it.
  def actor_changed(%{assigns: %{can_admin: true}} = socket), do: socket
  def actor_changed(%{assigns: %{org_id: org_id, workflow_id: id}} = socket), do: empty(socket, org_id, id)

  # -- events ------------------------------------------------------------------------------------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event(event, params, socket) when event in @events do
    cond do
      not TenantActor.admin?(socket) -> {:noreply, say(socket, {:error, gettext("Only an admin can change workflows. Nothing was saved.")})}
      socket.assigns.draft == nil -> {:noreply, say(socket, {:error, gettext("There is no workflow open here. Nothing was saved.")})}
      true -> {:noreply, act(event, params, socket)}
    end
  end

  defp act("change", params, socket), do: socket |> assign(said: nil) |> typed(params["w"])
  defp act("save", params, socket), do: socket |> typed(params["w"]) |> save()

  # The person has read what somebody else changed, and saves over that version and no later one.
  defp act("save_over", _params, %{assigns: %{theirs: %{version: version}}} = socket), do: socket |> assign(based_on: version) |> save()
  defp act("load_theirs", _params, %{assigns: %{theirs: %{}, based_on: based_on}} = socket),
    do: socket |> assign(own: [], dropped: [based_on]) |> open({:ok, gettext("This is the workflow as it is stored now. What you had typed is gone.")})

  defp act("open_door", _params, socket), do: door(socket, &Door.open/2, gettext("Members can now enroll contacts in this workflow."))
  defp act("close_door", _params, socket), do: door(socket, &Door.close/2, gettext("Only admins can start this workflow now. Runs that are open go on."))

  defp act("add_step", params, %{assigns: %{draft: draft}} = socket) do
    case Draft.add_step(draft, params["after"], params["outcome"]) do
      {:ok, draft, key} -> socket |> put_draft(draft) |> point(key, gettext("This step is new. Say what happens in it."))
      {:error, _reason} -> gone(socket)
    end
  end

  defp act("remove_step", %{"key" => key}, %{assigns: %{draft: draft}} = socket) do
    was = name(draft, key)

    case Draft.remove_step(draft, key) do
      {:ok, draft} ->
        left = for {card, at} <- Enum.with_index(draft["steps"], 1), {_outcome, ""} <- Draft.outcomes(card), uniq: true, do: gettext("step %{position}", position: at)
        next = if left == [], do: gettext("What led to it goes on to the step after it."), else: gettext("Say where the workflow goes now after %{left}.", left: Enum.join(left, " " <> gettext("and") <> " "))
        socket |> put_draft(draft) |> point(:steps, gettext("%{was} was removed. %{next}", was: was, next: next))

      {:error, :last_step} ->
        point(socket, key, gettext("A workflow has at least one step."))

      {:error, :unknown_step} ->
        gone(socket)
    end
  end

  defp act("move_step", %{"key" => key, "to" => direction}, %{assigns: %{draft: draft}} = socket) do
    case Draft.move_step(draft, key, direction) do
      {:ok, draft} -> socket |> put_draft(draft) |> point(key, gettext("This is step %{position} now. Where the steps lead was not changed.", position: position(draft, key)))
      {:error, _reason} -> gone(socket)
    end
  end

  defp act("add_row", %{"list" => list} = params, %{assigns: %{draft: draft}} = socket) do
    case Draft.add_row(draft, params["key"], list) do
      {:ok, draft} -> socket |> put_draft(draft) |> point(params["key"] || :conditions, gettext("%{row} %{number} was added below.", row: row(list), number: count(draft, params["key"], list)))
      {:error, _reason} -> gone(socket)
    end
  end

  defp act("remove_row", %{"list" => list, "index" => index} = params, %{assigns: %{draft: draft}} = socket) do
    with {at, ""} <- Integer.parse(to_string(index)), {:ok, draft} <- Draft.remove_row(draft, params["key"], list, at) do
      socket |> put_draft(draft) |> point(params["key"] || :conditions, gettext("%{row} %{number} was removed.", row: row(list), number: at + 1))
    else
      _none -> gone(socket)
    end
  end

  defp act(_event, _params, socket), do: gone(socket)

  defp door(%{assigns: %{samen_mount: mount, org_id: org_id, acting_scope: acting, workflow: %{} = workflow}} = socket, change, done) do
    case change.(TenantActor.write_scope(mount, org_id, acting), workflow) do
      :ok -> socket |> assign(door: Door.state(workflow)) |> say({:ok, done})
      {:error, :not_possible} -> say(socket, {:error, gettext("Members can only enroll contacts in a workflow that a person starts and that sends emails. Nothing was changed.")})
      {:error, _reason} -> say(socket, {:error, gettext("That could not be done right now. Nothing was changed; try again.")})
    end
  end

  defp door(socket, _change, _done), do: gone(socket)

  defp gone(socket), do: say(socket, {:error, gettext("That is not on this page any more. Nothing was changed.")})

  # What the form holds now. A form that was filled in on another version comes back after a lost connection: the stored settings it
  # stands on are not known then, so nothing of the version that is stored now is taken for them.
  defp typed(%{assigns: %{draft: draft, own: own, dropped: dropped, opened: opened}} = socket, %{} = form) do
    base = form["base"]

    cond do
      # Sent before the page had shown the version that was loaded instead.
      base in dropped ->
        socket

      base in ["", nil, socket.assigns.based_on | own] ->
        socket |> put_more(form) |> put_draft(Draft.from_params(draft, form))

      is_binary(base) ->
        {blank, _opened} = Draft.open(nil)
        socket = assign(socket, based_on: base, lost: true, theirs: %{version: opened.version, changes: nil})
        socket |> put_more(form) |> put_draft(blank |> Draft.from_params(form) |> Draft.forget())

      true ->
        socket
    end
  end

  defp typed(socket, _no_form), do: socket

  defp put_more(socket, %{"more" => %{} = more}), do: assign(socket, more: more, more_error: nil)
  defp put_more(socket, _no_more), do: socket

  defp save(%{assigns: %{draft: draft, opened: opened, org_id: org_id}} = socket) do
    more = OperatorFields.changes(Mount.resource(socket.assigns.samen_mount, Workflow), socket.assigns.workflow, socket.assigns.more)
    attrs = draft |> Draft.attrs(opened) |> Map.merge(more)
    problems = problems(draft, opened, org_id)

    cond do
      attrs == %{} -> say(socket, {:ok, gettext("There is nothing to save: the workflow is stored as it is here.")})
      problems == [] -> write(socket, attrs)
      true -> socket |> assign(checked: true, problems: problems) |> say({:problems, nil})
    end
  end

  # What a save would be refused for. Steps that are not changed are not judged again, so a name can be changed beside them.
  defp problems(draft, opened, org_id) do
    all = Problems.of(draft, opened, org_id)
    if opened.state == :new or Enum.any?([:steps, :resource_key], &is_map_key(Draft.attrs(draft, opened), &1)), do: all, else: Enum.filter(all, &(&1.step == nil))
  end

  defp write(%{assigns: %{samen_mount: mount, org_id: org_id, acting_scope: acting, workflow_id: id, based_on: based_on}} = socket, attrs) do
    case Reads.save(mount, TenantActor.write_scope(mount, org_id, acting), id, attrs, based_on) do
      {:ok, %{id: ^id}} -> open(socket, {:ok, gettext("Saved.")})
      {:ok, %{id: new}} -> socket |> assign(workflow_id: new) |> open({:ok, gettext("Saved as a draft. Activate it in the list of workflows when it is ready.")}) |> push_patch(to: editor_path(mount, org_id, new))
      {:error, :changed} -> changed(socket)
      {:error, :not_found} -> say(socket, {:error, gettext("This workflow is not there any more, so nothing was saved. What you typed is still on this page.")})
      {:error, {:fields, error}} -> socket |> assign(more_error: error) |> say({:error, gettext("Not saved: something under \"More to fill in\" has to be put right first. It says there what.")})
      {:error, message} -> say(socket, {:error, gettext("Not saved: %{reason}", reason: message)})
    end
  end

  defp changed(%{assigns: %{samen_mount: mount, acting_scope: scope, workflow_id: id, opened: opened}} = socket) do
    case Reads.get_workflow_result(mount, scope, id) do
      {:ok, workflow} ->
        {_draft, now} = Draft.open(workflow)
        changes = if socket.assigns.lost, do: nil, else: Draft.differences(opened, now)
        socket |> assign(theirs: %{version: now.version, changes: changes}) |> say({:changed, nil})

      {:error, _reason} ->
        say(socket, {:error, gettext("This workflow was changed by somebody else and could not be read again. Nothing was saved. What you typed is still on this page.")})
    end
  end

  defp position(draft, key), do: Enum.find_index(draft["steps"], &(&1["key"] == key)) + 1
  defp name(draft, key), do: if(card = Draft.step(draft, key), do: EditorCard.called(card, position(draft, key)))
  defp row(list), do: %{"conditions" => gettext("Condition"), "actions" => gettext("Action"), "choices" => gettext("Choice")}[list]
  defp count(draft, nil, list), do: length(draft[list])
  defp count(draft, key, list), do: length(Draft.step(draft, key)[list])

  # -- render ------------------------------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="automation-editor">
      <.app_shell>
        <:sidebar>
          <.automation_sidebar mount={@samen_mount} org_id={@org_id} active={:automation} return_to={@return_to} />
        </:sidebar>

        <.topbar title={title(@workflow_id, @workflow)} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Automation"), gettext("Workflow")]}>
          <:actions>
            <a href={list_path(@samen_mount, @org_id)} class="btn" style="text-decoration:none">{gettext("All workflows")}</a>
            <a :if={@workflow} href={runs_path(@samen_mount, @org_id, @workflow.id)} class="btn" style="text-decoration:none">{gettext("Its runs")}</a>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Workflow")} nothing={gettext("there is no workflow to edit")} />
        <% not @can_admin -> %>
          <.said said={@said} />
          <div class="wrap"><.empty_state title={gettext("Only an admin can change workflows")} body={gettext("Ask an admin of your organisation. The list of workflows is open to you.")} /></div>
        <% @found == :unavailable -> %>
          <div class="wrap"><.error_state body={Guard.message()} /></div>
        <% @draft == nil -> %>
          <div class="wrap"><.empty_state title={gettext("Workflow not found")} body={gettext("There is no such workflow in this organisation.")} /></div>
        <% true -> %>
          <%!-- What a save answers stands here, and the form moves the focus here as it is sent. --%>
          <div id="workflow-answer" class="wf-answer" tabindex="-1">
            <.said said={@said} />
            <div :if={@problems != [] or @theirs} class="wrap wf-editor">
              <.refused :if={@problems != []} problems={@problems} draft={@draft} focus={match?({_, :problems, _}, @said) && elem(@said, 0)} />
              <.theirs :if={@theirs} theirs={@theirs} focus={match?({_, :changed, _}, @said) && elem(@said, 0)} />
            </div>
          </div>

          <div class="wrap wf-editor">
            <p :if={runs(@open_runs)} class="card wf-note" id="workflow-open-runs">{runs(@open_runs)}</p>

            <div :if={@door in [{:ok, :open}, {:ok, :closed}]} class="card wf-note" id="workflow-door">
              <p style="margin:0 0 8px">
                <%= if @door == {:ok, :open} do %>
                  {gettext("Members can enroll contacts in this workflow, on the page of the sequences.")}
                <% else %>
                  {gettext("Only admins can start this workflow. You can let members enroll contacts in it, on the page of the sequences.")}
                <% end %>
              </p>
              <.button :if={@door == {:ok, :closed}} type="button" phx-click="open_door" id="open-door">{gettext("Let members enroll contacts")}</.button>
              <.button :if={@door == {:ok, :open}} type="button" phx-click="close_door" id="close-door">{gettext("Let only admins start it")}</.button>
            </div>

            <form id="workflow-form" phx-change="change" phx-submit={JS.focus(to: "#workflow-answer") |> JS.push("save")} novalidate>
              <input type="hidden" name="w[base]" value={@based_on} />

              <section class="card wf-step" aria-labelledby="workflow-start-h">
                <div class="wf-head"><h3 id="workflow-start-h">{gettext("When it starts")}</h3></div>
                <div class="wf-fields">
                  <.field id="workflow-name" name="w[name]" label={gettext("Name")} value={@draft["name"]} />
                  <.field id="workflow-trigger" name="w[trigger_kind]" label={gettext("It starts when")} type="select" options={triggers()} value={@draft["trigger_kind"]} />
                  <.field
                    id="workflow-resource"
                    name="w[resource_key]"
                    label={gettext("Kind of record")}
                    value={@draft["resource_key"]}
                    list="workflow-resources"
                    hint={if @draft["trigger_kind"] == "resource_event", do: gettext("The name of the resource, such as MyApp.Crm.Person."), else: gettext("Optional. The conditions and the steps can use the fields of these records.")}
                  />
                  <datalist id="workflow-resources"><option :for={name <- @pick.resources} value={name}>{Meaning.humanize(name |> String.split(".") |> List.last() |> Macro.underscore())}</option></datalist>
                  <.field :if={@draft["trigger_kind"] == "resource_event"} id="workflow-event" name="w[event]" label={gettext("What happens")} type="select" options={happens()} value={@draft["event"]} />
                  <.field
                    :if={@draft["trigger_kind"] == "schedule"}
                    id="workflow-cron"
                    name="w[schedule_cron]"
                    label={gettext("Times")}
                    value={@draft["schedule_cron"]}
                    hint={gettext("Five fields: minute, hour, day of the month, month, day of the week. 0 9 * * 1 is every Monday at 9:00.")}
                  />
                  <.field
                    :if={@draft["trigger_kind"] == "schedule"}
                    id="workflow-time-zone"
                    name="w[schedule_time_zone]"
                    label={gettext("Time zone of these times")}
                    type="select"
                    options={time_zones(@draft["schedule_time_zone"])}
                    value={@draft["schedule_time_zone"]}
                    hint={gettext("The workflow keeps this time zone when that of the workspace changes.")}
                  />
                </div>
              </section>

              <section class="card wf-step" id="workflow-conditions" aria-labelledby="workflow-conditions-h">
                <div class="wf-head"><h3 id="workflow-conditions-h">{gettext("Only if")}</h3></div>
                <.here at={at(@here, :conditions)} />
                <p class="wf-hint">{gettext("All conditions have to match, or the workflow does not start. The lists offer the fields a workflow may use.")}</p>
                <.conditions rows={@draft["conditions"]} name="w[conditions]" id="workflow-condition" fields={@pick.fields} of={gettext("the workflow")} />
              </section>

              <h2 class="wf-steps-h">{gettext("Steps")}</h2>
              <.here at={at(@here, :steps)} />
              <input type="hidden" name="w[steps][_]" value="" />
              <.step
                :for={{card, position} <- Enum.with_index(@draft["steps"], 1)}
                card={card}
                position={position}
                draft={@draft}
                opened={@opened}
                pick={@pick}
                problems={for(%{step: step, message: message} <- @problems, step == card["key"], do: message)}
                here={at(@here, card["key"])}
              />

              <section :if={OperatorFields.asks?(Mount.resource(@samen_mount, Workflow))} class="card wf-step" id="workflow-more" aria-labelledby="workflow-more-h">
                <div class="wf-head"><h3 id="workflow-more-h">{gettext("More to fill in")}</h3></div>
                <div class="wf-fields">
                  <OperatorFields.inputs
                    resource={Mount.resource(@samen_mount, Workflow)}
                    form={OperatorFields.form(Mount.resource(@samen_mount, Workflow), @workflow, @more, as: "w[more]", id: "workflow-more", error: @more_error)}
                  />
                </div>
              </section>

              <div class="wf-save">
                <.button variant="primary" type="submit" id="save-workflow" busy_text={gettext("Saving…")}>{if @workflow_id, do: gettext("Save"), else: gettext("Create workflow")}</.button>
                <span class="wf-hint">{gettext("Nothing is stored before you save.")}</span>
              </div>
            </form>

            <div :if={@workflow && OperatorFields.fields(Mount.resource(@samen_mount, Workflow)) != []} class="card" style="padding:0 20px 18px">
              <OperatorFields.more_fields resource={Mount.resource(@samen_mount, Workflow)} record={@workflow} />
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  attr :said, :any, required: true

  defp said(assigns) do
    ~H"""
    <div :if={match?({_, kind, _} when kind in [:ok, :error], @said)} class="wrap" style="margin-bottom:0">
      <div
        id={"editor-said-#{elem(@said, 0)}"}
        class={["card", "wf-said", elem(@said, 1) == :error && "form-error"]}
        role={if elem(@said, 1) == :error, do: "alert", else: "status"}
        tabindex="-1"
        phx-mounted={JS.focus()}
      >
        {elem(@said, 2)}
      </div>
    </div>
    """
  end

  attr :problems, :list, required: true
  attr :draft, :map, required: true
  attr :focus, :any, required: true, doc: "a new number to take the focus, or false"

  defp refused(assigns) do
    ~H"""
    <section class="card wf-problems-all" id="workflow-problems" aria-labelledby="workflow-problems-h">
      <h3 id="workflow-problems-h">{gettext("Not saved yet")}</h3>
      <p :if={@focus} id={"workflow-problems-#{@focus}"} tabindex="-1" role="alert" phx-mounted={JS.focus()}>
        {if length(@problems) == 1, do: gettext("One thing has to be put right first."), else: gettext("%{count} things have to be put right first.", count: length(@problems))}
      </p>
      <ul>
        <li :for={%{step: key, message: message} <- @problems}>
          <a :if={key && Draft.step(@draft, key)} href={"#step-#{key}"}>{name(@draft, key)}</a><span :if={key && Draft.step(@draft, key)}>. </span>{message}
        </li>
      </ul>
    </section>
    """
  end

  attr :theirs, :map, required: true
  attr :focus, :any, required: true

  defp theirs(assigns) do
    ~H"""
    <section class="card wf-theirs" id="workflow-theirs" aria-labelledby="workflow-theirs-h">
      <h3 id="workflow-theirs-h">{gettext("Somebody else changed this workflow")}</h3>
      <p id={"workflow-theirs-#{@focus}"} tabindex="-1" role="alert" phx-mounted={@focus && JS.focus()}>{gettext("Your changes are not saved. They are still on this page.")}</p>
      <p :if={@theirs.changes == nil}>
        {gettext("It was changed while this page had no connection. Stored settings that this page does not show, such as the address of a webhook, have to be typed again before you save yours.")}
      </p>
      <p :if={@theirs.changes not in [nil, []]}>{gettext("What was changed: %{changes}.", changes: Enum.map_join(@theirs.changes, ", ", &change/1))}</p>
      <div class="wf-tools">
        <.button type="button" phx-click="load_theirs" id="load-theirs">{gettext("Load the stored version")}</.button>
        <.button type="button" phx-click="save_over" id="save-over" busy_text={gettext("Saving…")}>{gettext("Save mine over it")}</.button>
      </div>
      <p class="wf-hint">{gettext("Loading the stored version drops what you typed. Saving yours replaces what you changed, and leaves the rest as it is stored now. The steps go together: when you changed one of them, all of them become yours.")}</p>
    </section>
    """
  end

  defp fields, do: %{"name" => gettext("the name"), "trigger_kind" => gettext("when it starts"), "resource_key" => gettext("the kind of record"), "event" => gettext("what starts it"), "schedule_cron" => gettext("the times"), "schedule_time_zone" => gettext("the time zone of the times"), "conditions" => gettext("the conditions")}

  defp change({:step, what, step}), do: gettext("the step \"%{step}\" was %{what}", step: step["title"] || Samen.UI.Names.words(step["kind"]), what: what)
  defp change(:order), do: gettext("the order of the steps")
  defp change(field), do: fields()[field]

  defp at({where, said}, where), do: said
  defp at(_elsewhere, _where), do: nil

  # A new schedule gets the default of the workspace when it is saved, and one that names a zone the database dropped keeps it.
  defp time_zones(""), do: [{gettext("The workspace's time zone"), ""} | time_zones(nil)]
  defp time_zones(chosen), do: for(zone <- Enum.uniq(TimeZones.names() ++ List.wrap(chosen)), do: {if(TimeZones.known?(zone), do: TimeZones.label(zone), else: zone), zone})

  defp title(nil, _workflow), do: gettext("New workflow")
  defp title(_id, %{name: name}), do: name
  defp title(_id, _none), do: gettext("Workflow")

  defp runs({:ok, 0}), do: nil
  defp runs({:ok, count}) do
    ngettext(
      "One run of this workflow is under way. It finishes as the workflow was when it began; a save changes the runs that begin after it.",
      "%{count} runs of this workflow are under way. They finish as the workflow was when they began; a save changes the runs that begin after it.",
      count
    )
  end

  defp runs({:error, _reason}), do: gettext("The runs under way could not be counted. They finish as the workflow was when they began.")
end
