defmodule Samen.Web.Automation.RunLive do
  @moduledoc false
  # One run of a workflow - `/automation/runs/:id` (ADR-061 §6): where it is, the record it is about, the decision it waits for, what
  # it did, and its history. Every active member who can read the workflow reads it; any other id is "not found".
  #
  # ## The decision
  #
  # Somebody who can take it gets a form: a note, and one button for each choice. The form carries the number of the move the page
  # showed, so a button pressed on a page that is out of date changes nothing, and the page says who decided meanwhile. Whether the
  # person may decide is judged by `Samen.Automation.Decide` at the click, by their membership as it is then. The page of somebody else
  # says who is asked.
  #
  # ## Cancel and release
  #
  # An admin can cancel an open run, and let the held runs of its workflow go on. `Samen.Automation.Runs` judges the person again.
  #
  # ## Protected fields
  #
  # The note of a decision, the names of people and the card of the record come resolved for the plane of the viewer
  # (`Samen.Web.Automation.RunReads`): clear for the organisation, `••••` on the operator plane, where the page has no buttons.
  # "More fields" (`Samen.Web.OperatorFields`) shows no protected value: a run takes no vaulted field.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Automation.Live, only: [assign_mount: 2, automation_sidebar: 1, run_state: 1, runs_path: 2, runs_path: 3, said: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.UI.Sentence
  alias Phoenix.LiveView.JS
  alias Samen.Automation.{Decide, Runs}
  alias Samen.UI.Value
  alias Samen.Web.Automation.{RunReads, RunsLive, RunText}
  alias Samen.Web.CRM.SequencesLive
  alias Samen.Web.{CurrentOrg, LoadOnce, Mount, OperatorFields, TenantActor}
  alias Samen.Web.Reads.Guard
  require TenantActor

  @open [:queued, :running, :waiting]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, LoadOnce.mounted(socket, session, {org_id, params["id"]}, &load(&1, org_id, params["id"]))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    id = params["id"] || socket.assigns.run_id
    {:noreply, socket |> assign(return_to: return_path(uri), said: nil) |> LoadOnce.params({org_id, id}, &load(&1, org_id, id))}
  end

  @doc false
  def load(socket, nil, id) do
    socket
    |> empty(nil, id)
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), acting_scope: nil, actor_state: :ok, can_admin: false)
  end

  def load(socket, org_id, id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> socket |> empty(org_id, id) |> read()
      {:refused, socket} -> empty(socket, org_id, id)
    end
  end

  defp empty(socket, org_id, id) do
    socket
    |> assign_new(:return_to, fn -> nil end)
    |> assign_new(:said, fn -> nil end)
    |> assign(no_org: false, org_id: org_id, run_id: id, found: :not_found, run: nil, workflow: nil, history: [], history_error: false, emails: [], emails_error: false, people: %{}, card: nil, question: nil)
  end

  defp read(%{assigns: %{samen_mount: mount, acting_scope: scope, run_id: id}} = socket) do
    with true <- RunReads.configured?(mount), {:ok, %{run: run, workflow: workflow}} <- RunReads.get(mount, scope, id) do
      question = question(socket, run)
      history = RunReads.history(mount, scope, run)
      moves = Guard.value(history, [])
      emails = RunReads.emails(mount, scope, run)
      asked = with({:ok, %{choices: choices}} <- question, do: Enum.map(choices, & &1.first), else: (_ -> []))

      assign(socket,
        found: :ok,
        run: run,
        workflow: workflow,
        question: question,
        history: moves,
        history_error: match?({:error, _}, history),
        emails: Guard.value(emails, []),
        emails_error: match?({:error, _}, emails),
        people: RunReads.people(mount, scope, [run.started_by, run.assignee_id] ++ asked ++ Enum.map(moves, & &1.actor_id)),
        card: RunReads.card(mount, scope, run)
      )
    else
      false -> assign(socket, found: :not_configured)
      {:error, reason} -> assign(socket, found: reason)
    end
  end

  # What this person can decide here now, or why not; nil for a run that waits for nobody.
  defp question(socket, %{state: :waiting} = run) do
    if run.assignee_id || run.assignee_role, do: Decide.question(write_scope(socket), run.id)
  end

  defp question(_socket, _run), do: nil

  defp write_scope(%{assigns: %{samen_mount: mount, org_id: org_id, acting_scope: acting}}), do: TenantActor.write_scope(mount, org_id, acting)

  @doc false
  def actor_regained(%{assigns: %{org_id: org_id, run_id: id}} = socket), do: load(socket, org_id, id)

  @doc false
  def actor_lost(%{assigns: %{org_id: org_id, run_id: id}} = socket), do: socket |> assign(said: nil) |> empty(org_id, id)

  @doc false
  # The buttons were made for the role the person had.
  def actor_changed(%{assigns: %{run: nil}} = socket), do: socket
  def actor_changed(socket), do: read(socket)

  # -- events ------------------------------------------------------------------------------------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("decide", %{"choice" => choice, "seq" => seq} = params, %{assigns: %{run: %{} = run}} = socket) when is_binary(choice) do
    case Integer.parse(to_string(seq)) do
      {seq, ""} when seq >= 0 ->
        answer = Decide.decide(write_scope(socket), run.id, seq, choice, note: params["note"])
        socket = again(socket)
        {:noreply, assign(socket, said: decided(answer, seq, socket.assigns))}

      _no_number ->
        {:noreply, assign(socket, said: {:error, RunText.refusal(:unknown_choice)})}
    end
  end

  def handle_event(event, _params, %{assigns: %{run: %{} = run, samen_mount: mount}} = socket) when event in ["cancel", "release"] do
    said =
      cond do
        not TenantActor.admin?(socket) -> {:error, RunText.run_refusal(:forbidden)}
        event == "cancel" -> cancelled(Runs.cancel(write_scope(socket), run.id, RunsLive.opts(mount)))
        true -> released(Runs.release(write_scope(socket), run.workflow_id, RunsLive.opts(mount)))
      end

    {:noreply, socket |> again() |> assign(said: said)}
  end

  def handle_event(event, _params, socket) when event in ["decide", "cancel", "release"], do: {:noreply, assign(socket, said: {:error, RunText.refusal(:not_found)})}

  defp again(%{assigns: %{org_id: org_id, run_id: id}} = socket), do: load(socket, org_id, id)

  defp cancelled({:ok, _run}), do: {:ok, gettext("The run was cancelled.")}
  defp cancelled({:error, reason}), do: {:error, RunText.run_refusal(reason)}

  defp released({:ok, _count}), do: {:ok, gettext("The held runs of this workflow go on.")}
  defp released({:error, reason}), do: {:error, RunText.run_refusal(reason)}

  defp decided({:ok, :decided}, _seq, _assigns), do: {:ok, gettext("Your decision was recorded.")}
  defp decided({:ok, :second_person_needed}, _seq, _assigns), do: {:ok, gettext("Your choice was recorded. Somebody else has to confirm it before the run goes on.")}
  defp decided({:error, :already_decided}, seq, assigns), do: {:error, ended_by(Enum.find(assigns.history, &(&1.seq == seq + 1)), assigns) ++ [" ", gettext("Nothing was changed.")]}
  defp decided({:error, reason}, _seq, _assigns), do: {:error, RunText.refusal(reason)}

  # How the step ended that the person's page still showed.
  defp ended_by(%{outcome: "cancel"} = move, assigns), do: Sentence.fill(gettext("<person/> cancelled this run on <time/>."), person: name(assigns.people, move.actor_id), time: Value.show(move.inserted_at))

  defp ended_by(%{cause: :click} = move, assigns),
    do:
      Sentence.fill(gettext("<person/> decided this on <time/>: <choice/>."),
        person: name(assigns.people, move.actor_id),
        time: Value.show(move.inserted_at),
        choice: RunText.outcome(RunReads.steps(assigns.run), move.from_step, move.outcome)
      )

  defp ended_by(%{cause: :clock} = move, _assigns), do: [gettext("The time limit passed on %{time}.", time: Value.show(move.inserted_at))]
  defp ended_by(_unknown, _assigns), do: [gettext("This run no longer waits for that decision.")]

  defp name(people, id), do: RunReads.person(people, id) || gettext("Somebody")

  # -- render ------------------------------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign(assigns, steps: if(assigns.run, do: RunReads.steps(assigns.run), else: []))

    ~H"""
    <div id="automation-run">
      <.app_shell>
        <:sidebar>
          <.automation_sidebar mount={@samen_mount} org_id={@org_id} active={:automation_runs} return_to={@return_to} />
        </:sidebar>

        <.topbar title={if @workflow, do: @workflow.name, else: gettext("Run")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Automation"), gettext("Runs")]}>
          <:actions>
            <a href={runs_path(@samen_mount, @org_id)} class="btn" style="text-decoration:none">{gettext("All runs")}</a>
            <.button :if={@can_admin and held?(@run)} type="button" phx-click="release" id="release-run" busy_text={gettext("Releasing…")}>{gettext("Let held runs go on")}</.button>
            <.button
              :if={@can_admin and open?(@run)}
              type="button"
              phx-click="cancel"
              id="cancel-run"
              busy_text={gettext("Cancelling…")}
              confirm={gettext("Cancel this run? What it did already stays done.")}
            >
              {gettext("Cancel run")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Run")} nothing={gettext("there is no run to show")} />
        <% @found == :unavailable -> %>
          <div class="wrap"><.error_state body={Guard.message()} /></div>
        <% @found != :ok -> %>
          <div class="wrap"><.empty_state title={gettext("Run not found")} body={gettext("There is no such run in this organisation, or its workflow is gone.")} /></div>
        <% true -> %>
          <.said said={@said} />

          <div class="wrap">
            <section id="run-now" class="card" style="padding:14px 16px" aria-labelledby="run-now-h">
              <div class="gtitle" style="margin-top:0">
                <h3 id="run-now-h">{gettext("This run")}</h3>
                <.run_state run={@run} />
              </div>
              <dl class="run-facts">
                <div><dt>{gettext("Started")}</dt><dd>{Value.show(@run.inserted_at)} {started_by(@run, @people)}</dd></div>
                <div :if={@run.current_step}><dt>{gettext("Step")}</dt><dd>{RunText.step(@steps, @run.current_step)}</dd></div>
                <div :if={@run.wake_at && goes_on?(@run, @steps)}><dt>{if asks?(@run), do: gettext("Time limit"), else: gettext("Goes on")}</dt><dd>{Value.show(@run.wake_at)}</dd></div>
                <div :if={@run.finished_at}><dt>{gettext("Ended")}</dt><dd>{Value.show(@run.finished_at)}</dd></div>
                <div :if={RunText.reason(@run.error_kind)}><dt>{gettext("Why")}</dt><dd id="run-reason">{RunText.reason(@run.error_kind)}</dd></div>
                <div><dt>{gettext("Workflow")}</dt><dd><a href={runs_path(@samen_mount, @org_id, @workflow.id)}>{gettext("All runs of %{name}", name: @workflow.name)}</a></dd></div>
              </dl>
              <div :if={@card} id="run-record" style="margin-top:10px"><.object_card card={@card} /></div>
              <OperatorFields.more_fields resource={Mount.resource(@samen_mount, Run)} record={@run} />
            </section>

            <.decision :if={@question} question={@question} run={@run} steps={@steps} people={@people} me={@acting_scope.actor[:id]} />

            <section :if={@run.outcome not in [nil, []]} id="run-did" class="card" style="padding:14px 16px" aria-labelledby="run-did-h">
              <div class="gtitle" style="margin-top:0"><h3 id="run-did-h">{gettext("What it did")}</h3></div>
              <ul style="margin:0;padding-left:18px">
                <li :for={done <- @run.outcome}>{RunText.action(done)}: {done(done)}</li>
              </ul>
            </section>

            <section :if={@emails != [] or @emails_error} id="run-emails" class="card" style="padding:14px 16px" aria-labelledby="run-emails-h">
              <div class="gtitle" style="margin-top:0"><h3 id="run-emails-h">{gettext("Emails")}</h3></div>
              <p :if={@emails_error} role="alert">{Guard.message()}</p>
              <ul style="margin:0;padding-left:18px">
                <li :for={email <- @emails} class="run-email" id={"email-#{email.visit}"} style="margin-bottom:6px">
                  <b>{RunText.step(@steps, step_of(email, @history))}</b>: {SequencesLive.step_status_label(email.status)}<span :if={email.sent_at}> {gettext("on %{at}", at: Value.show(email.sent_at))}</span><span :if={SequencesLive.step_reason(email)}>. {SequencesLive.step_reason(email)}.</span>
                </li>
              </ul>
            </section>

            <section id="run-history" class="card" style="padding:14px 16px" aria-labelledby="run-history-h">
              <div class="gtitle" style="margin-top:0"><h3 id="run-history-h">{gettext("History")}</h3></div>
              <p :if={@history_error} role="alert">{Guard.message()}</p>
              <ol style="margin:0;padding-left:18px">
                <li :for={move <- @history} class="run-move" id={"move-#{move.seq}"} style="margin-bottom:8px">
                  <div><b>{moved(move, @steps)}</b></div>
                  <div style="font-size:12px;color:var(--muted)">
                    {Value.show(move.inserted_at)}<span :if={move.cause == :click}> · {name(@people, move.actor_id)}</span><span :if={move.to_step}> {gettext("· then %{step}", step: RunText.step(@steps, move.to_step))}</span>
                  </div>
                  <blockquote :if={move.note not in [nil, ""]} class="run-note" style="margin:4px 0 0;white-space:pre-wrap;overflow-wrap:anywhere">{move.note}</blockquote>
                </li>
              </ol>
            </section>

            <section :if={@steps != []} id="run-steps" class="card" style="padding:14px 16px" aria-labelledby="run-steps-h">
              <div class="gtitle" style="margin-top:0"><h3 id="run-steps-h">{gettext("The steps it follows")}</h3></div>
              <ol style="margin:0;padding-left:18px">
                <li :for={step <- @steps} aria-current={step["key"] == @run.current_step && "step"} style="margin-bottom:6px">
                  <b>{RunText.step(@steps, step["key"])}</b><span :if={actions(step) != []}>: {actions(step) |> Enum.map_join(", ", &RunText.action/1)}</span>
                </li>
              </ol>
            </section>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  attr :question, :any, required: true
  attr :run, :any, required: true
  attr :steps, :list, required: true
  attr :people, :map, required: true
  attr :me, :any, required: true

  defp decision(%{question: {:ok, question}} = assigns) do
    assigns = assign(assigns, q: question)

    ~H"""
    <section id="run-decision" class="card" style="padding:14px 16px" aria-labelledby="run-decision-h">
      <div class="gtitle" style="margin-top:0"><h3 id="run-decision-h">{gettext("Your decision: %{step}", step: RunText.step(@steps, @q.step))}</h3></div>
      <form id={"decide-#{@run.id}-#{@q.seq}"} phx-submit={JS.focus(to: "#run-answer") |> JS.push("decide")}>
        <input type="hidden" name="seq" value={@q.seq} />
        <label for="decision-note" class="field-label" style="display:block;font-size:12px;font-weight:600">{gettext("Note (optional)")}</label>
        <textarea id="decision-note" name="note" rows="3" maxlength="2000" aria-describedby="decision-note-help" style="width:100%;max-width:560px"></textarea>
        <p id="decision-note-help" style="margin:4px 0 12px;font-size:12px;color:var(--muted)">
          {gettext("Your organisation sees the note in the history of this run.")}<span :if={Enum.any?(@q.choices, & &1.second_person)}>
            {gettext("Where two people are needed, the second one writes it.")}</span>
        </p>
        <div style="display:flex;flex-wrap:wrap;gap:8px">
          <div :for={choice <- @q.choices}>
            <.button type="submit" name="choice" value={choice.key} disabled={choice.first != nil and choice.first == @me} aria-describedby={choice.second_person && "two-#{choice.key}"} busy_text={gettext("Saving…")}>
              {RunText.outcome(@steps, @q.step, choice.key)}
            </.button>
            <p :if={choice.second_person} id={"two-#{choice.key}"} style="margin:4px 0 0;font-size:12px;color:var(--muted)">
              <%= cond do %>
                <% choice.first == nil -> %>{gettext("Needs two people.")}
                <% choice.first == @me -> %>{gettext("You chose this. Somebody else has to confirm it.")}
                <% true -> %>{gettext("%{name} chose this. Confirm it to let the run go on.", name: name(@people, choice.first))}
              <% end %>
            </p>
          </div>
        </div>
      </form>
    </section>
    """
  end

  defp decision(assigns) do
    ~H"""
    <section id="run-asked" class="card" style="padding:14px 16px" aria-labelledby="run-asked-h">
      <div class="gtitle" style="margin-top:0"><h3 id="run-asked-h">{gettext("Waits for a decision")}</h3></div>
      <p style="margin:0"><%= for part <- waits_for(@question, @run, @people) do %>{part}<% end %></p>
    </section>
    """
  end

  defp waits_for({:error, :held}, _run, _people), do: [gettext("The workflow is stopped, so nobody can decide now.")]
  defp waits_for({:error, :too_late}, _run, _people), do: [gettext("The time limit has passed. The run goes on by itself within a few minutes.")]
  defp waits_for({:error, :unavailable}, _run, _people), do: [gettext("We couldn't check whether you can decide. Load the page again.")]
  defp waits_for({:error, :already_decided}, _run, _people), do: [gettext("Somebody has just decided. Load the page again.")]
  defp waits_for({:error, _not_you}, run, people), do: Sentence.fill(gettext("It is for <person/>."), person: RunText.asked(run, RunReads.person(people, run.assignee_id)))

  defp open?(run), do: run != nil and run.state in @open
  defp held?(run), do: open?(run) and run.held_at != nil
  defp asks?(run), do: run.assignee_id != nil or run.assignee_role != nil

  # At an email the clock only looks whether it went.
  defp goes_on?(run, steps), do: not Enum.any?(steps, &(&1["key"] == run.current_step and &1["kind"] == "email"))

  # The move with the number of the visit led to the step of the email.
  defp step_of(email, history), do: with(%{to_step: key} when key != nil <- Enum.find(history, &(&1.seq == email.visit)), do: key, else: (_ -> "?"))

  defp started_by(%{started_by: id}, people) when not is_nil(id), do: Sentence.fill(gettext("by <person/>"), person: name(people, id))
  defp started_by(%{trigger_kind: :schedule}, _people), do: gettext("by the schedule")
  defp started_by(%{trigger_kind: :manual}, _people), do: gettext("by hand")
  defp started_by(_run, _people), do: gettext("by an event")

  defp moved(%{outcome: "start"}, _steps), do: gettext("Started")
  defp moved(%{outcome: "cancel"}, _steps), do: gettext("Cancelled")
  defp moved(move, steps) do
    step = RunText.step(steps, move.from_step)
    step <> if(String.ends_with?(step, ["?", ".", "!"]), do: " ", else: ": ") <> RunText.outcome(steps, move.from_step, move.outcome)
  end

  defp actions(%{"config" => %{"actions" => actions}}) when is_list(actions), do: actions
  defp actions(_step), do: []

  defp done(%{"status" => "succeeded"}), do: gettext("done")
  defp done(%{"status" => status} = done), do: Samen.UI.Names.lower(status) <> if(done["error_kind"], do: " (" <> Samen.UI.Names.lower(to_string(done["error_kind"])) <> ")", else: "")
  defp done(_unknown), do: gettext("unknown")
end
