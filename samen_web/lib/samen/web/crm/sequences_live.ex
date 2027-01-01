defmodule Samen.Web.CRM.SequencesLive do
  @moduledoc """
  Framework CRM / **Sequences** page (`/crm/sequences`) — the tenant-plane surface over
  the Outreach scope (spec §I2 CRM sequences actually send, T75): the workflows that send emails and that members may enroll contacts in
  (`Samen.Sequences.Door`). Thin wiring over `Samen.Web.CRM.SequencesReads`; it re-implements no send and no enroll logic.

  ## What it shows

    * the org's **sequences**: the workflow's name and steps, whether members may enroll, and the way to its runs, which show each email;
    * the **earlier enrollments**, when there are any: the contacts who went through a sequence before workflows sent its emails, with where
      they stopped and what became of each email. Nothing changes them any more.

  ## Enroll flow

  A tenant-plane member enrolls a contact: the `:enroll_person` action of the sequence starts a run of its workflow, or refuses with a
  sentence, which the page shows. The affordance is offered on the tenant plane only (`Samen.Web.CRM.Live.writable?/1` — an operator does not
  author into a tenant's data; the kernel enforces regardless on the write). The form offers active sequences with a workflow only.

  The contact is found by name or address (`Samen.Web.CRM.Reads.find_contacts_result/4`), when the person asks and not at every key: names
  are encrypted, so each search opens contacts of the organisation. The form keeps the sequence and the contact that are chosen.

  ## Honest send state (never a fabricated "delivered")

  A `:queued | :blocked | :failed | :suppressed | :skipped` email is NEVER labelled "Delivered"/"Sent"; only a genuine `:delivered`, which a
  configured provider accepted, reads as delivered. When no provider is wired for the org (`SequencesReads.sends_configured?/1` is false) the
  page says so up front.

  ## No PII on this surface

  NONE of the three Outreach resources carry a vaulted (🔒) attribute — there is no `pii_`
  column on the scope. `Enrollment.person_id` is an OPAQUE uuid (never identity data), so
  this surface renders it as a short non-secret chip (the SAME posture the CRM dashboard's
  activity leaderboard renders `Task.owner_id`) and NEVER calls
  `Samen.Api.PiiResolution`/`Samen.Vault.reveal/3` — there is no vault field on this path.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CRM.Live, only: [assign_mount: 2, crm_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.Automation.Live
  alias Samen.Web.CRM.SequencesReads, as: Reads
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.ObjectRef.FieldValue

  @nothing_found %{text: "", contacts: [], more?: false, next: nil, error: nil}

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id) |> LoadOnce.mounted(session, org_id, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    socket
    |> ensure_return_to()
    |> ensure_notice()
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      scope_mounted: false,
      sends_configured: false,
      sequences: [],
      workflows: %{},
      enrollments: [],
      enrolled_in: %{},
      step_sends: %{},
      read_errors: []
    )
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read,
  # nothing can be written.
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id) do
    socket
    |> assign(found: @nothing_found, chosen: %{sequence_id: nil, person_id: nil})
    |> ensure_return_to()
    |> ensure_notice()
    |> assign(
      no_org: false,
      org_id: org_id,
      scope_mounted: false,
      sends_configured: false,
      sequences: [],
      workflows: %{},
      enrollments: [],
      enrolled_in: %{},
      step_sends: %{},
      read_errors: []
    )
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    # Three independent reads; a FAILED one is named in `read_errors` and shown as the kit
    # error state — never as "No sequences yet." or as a page without earlier enrollments (WP6).
    {sequences, e1} = section(Reads.sequences_result(mount, scope), [], :sequences)
    {enrollments, e2} = section(Reads.enrollments_result(mount, scope), [], :enrollments)
    # what the enrollments point at, by their ids: their sequence may be older than the ones listed
    {enrolled_in, e5} = section(Reads.sequences_by_id_result(mount, scope, Enum.map(enrollments, & &1.sequence_id)), %{}, :sequences)
    {workflows, e4} = section(Reads.workflows_result(scope, sequences ++ Map.values(enrolled_in)), %{}, :workflows)
    {step_sends, e3} = section(Reads.step_sends_by_enrollment_result(mount, scope, Enum.map(enrollments, & &1.id)), %{}, :step_sends)

    socket
    |> ensure_return_to()
    |> ensure_notice()
    |> assign(
      no_org: false,
      org_id: org_id,
      scope_mounted: Reads.scope_mounted?(mount),
      # The fail-honest predicate — read from the delivery seam, never assumed.
      sends_configured: Reads.sends_configured?(org_id),
      sequences: sequences,
      workflows: workflows,
      enrollments: enrollments,
      enrolled_in: enrolled_in,
      step_sends: step_sends,
      read_errors: Enum.uniq(e1 ++ e2 ++ e3 ++ e4 ++ e5)
    )
  end

  # A tagged read result as `{value, errors}`: the value (or `default`) and `[section]` iff the
  # read FAILED. A denial is not a failure (same empty value as ever).
  defp section({:ok, value}, _default, _section), do: {value, []}
  defp section({:error, :unavailable}, default, section), do: {default, [section]}
  defp section({:error, _denied}, default, _section), do: {default, []}

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  defp ensure_notice(socket) do
    socket
    |> assign_new(:enroll_notice, fn -> nil end)
    |> assign_new(:chosen, fn -> %{sequence_id: nil, person_id: nil} end)
    |> assign_new(:found, fn -> @nothing_found end)
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id)}
  end

  # The page draws the form again with every search, so what is chosen is kept here.
  def handle_event("choose", params, socket) do
    {:noreply, assign(socket, chosen: %{sequence_id: params["sequence_id"], person_id: params["person_id"]})}
  end

  def handle_event("find_contact", %{"text" => text}, %{assigns: %{can_write: true}} = socket) do
    {:noreply, find(socket, String.slice(text, 0, 200), nil)}
  end

  def handle_event("find_further", _params, %{assigns: %{can_write: true, found: %{next: next, text: text}}} = socket) when next != nil do
    {:noreply, find(socket, text, next)}
  end

  def handle_event(event, _params, socket) when event in ["find_contact", "find_further"], do: {:noreply, socket}

  def handle_event("enroll", %{"sequence_id" => sequence_id, "person_id" => person_id}, socket) do
    %{samen_mount: mount, acting_scope: scope} = socket.assigns

    person_id = normalize_person_id(person_id)

    socket =
      if is_nil(person_id) do
        assign(socket, enroll_notice: {:error, gettext("Find the contact by name first, then choose one.")})
      else
        # A FAILED existence check is not "not a contact" (WP6): say the check failed.
        case Samen.Web.CRM.Reads.contact_exists_result(mount, scope, person_id) do
          {:ok, true} ->
            enroll(socket, scope, sequence_id, person_id)

          {:error, :unavailable} ->
            assign(socket, enroll_notice: {:error, gettext("Could not check that contact right now — try again.")})

          _not_a_contact ->
            assign(socket, enroll_notice: {:error, gettext("That is not a contact in this workspace.")})
        end
      end

    {:noreply, socket}
  end

  defp find(socket, text, after_id) do
    %{samen_mount: mount, acting_scope: scope, chosen: chosen} = socket.assigns

    found =
      case Samen.Web.CRM.Reads.find_contacts_result(mount, scope, text, after_id) do
        {:ok, found} -> Map.merge(found, %{text: text, error: nil})
        {:error, _reason} -> %{@nothing_found | text: text, error: gettext("Could not search the contacts right now. Try again.")}
      end

    first = with [%{id: id} | _] <- found.contacts, do: id, else: (_ -> nil)
    assign(socket, found: found, enroll_notice: nil, chosen: %{chosen | person_id: first})
  end

  defp enroll(socket, scope, sequence_id, person_id) do
    with %{} = sequence <- Enum.find(enrollable(socket.assigns.sequences), &(&1.id == sequence_id)),
         :ok <- Reads.enroll_person(scope, sequence, person_id) do
      assign(socket, enroll_notice: {:ok, gettext("Contact enrolled. The workflow is starting; its runs show each email.")})
    else
      nil -> assign(socket, enroll_notice: {:error, gettext("Not enrolled: this sequence takes no contacts.")})
      {:error, nil} -> assign(socket, enroll_notice: {:error, gettext("The contact could not be enrolled. Nothing was started.")})
      {:error, message} -> assign(socket, enroll_notice: {:error, gettext("Not enrolled: %{reason}.", reason: message)})
    end
  end

  # A blank person id is an ERROR (nil) — never a minted stand-in contact.
  defp normalize_person_id(id) when is_binary(id) do
    case String.trim(id) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_person_id(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-sequences">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_sequences} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Sequences")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("CRM"), gettext("Sequences")]} />
        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Sequences")} nothing={gettext("there are no sequences to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("CRM org: %{org_id}", org_id: @org_id)}</span>

          <%= if not @scope_mounted do %>
            <div class="wrap">
              <.empty_state
                class="sequences-not-mounted"
                icon="✦"
                title={gettext("Sequences are not enabled for this workspace.")}
                body={gettext("This host has not mounted the Outreach scope. Mount Samen.Scopes.Outreach to enroll contacts into multi-step sequences.")}
              />
            </div>
          <% else %>
            <div class="wrap" style="display:flex;flex-direction:column;gap:18px;padding:16px 20px">
              <%!-- The fail-honest send banner. sends_configured? is read from the delivery
                   seam — never assumed. When no sender is wired, an email is recorded
                   :blocked (honest), NEVER faked delivered. --%>
              <div
                :if={not @sends_configured}
                id="sequences-sends-not-configured"
                data-state="not_configured"
                class="card"
                style="padding:12px 16px;display:flex;align-items:center;gap:10px"
              >
                <.pill variant="bad"><span id="sequences-send-badge">{gettext("No sender configured")}</span></.pill>
                <span style="color:var(--muted);font-size:12px;line-height:1.5">
                  <.sentence text={gettext("No email provider is wired for this workspace, so an email that comes due is recorded <b>blocked</b> — never delivered. Its run waits at that step until a provider is configured.")} />
                </span>
              </div>
              <div
                :if={@sends_configured}
                id="sequences-sends-configured"
                data-state="configured"
                style="font-size:12px;color:var(--muted)"
              >
                {gettext("A delivery provider is wired. An email that cannot be sent is recorded with the reason, never faked delivered.")}
              </div>

              <%!-- Enroll flow — tenant plane only (writable?). It starts a run of the sequence's workflow. --%>
              <div :if={@can_write} id="sequences-enroll">
                <%= cond do %>
                <% :sequences in @read_errors -> %>
                  <%!-- the sequences list below shows the error; no "create one first" advice here --%>
                <% @sequences == [] -> %>
                  <p style="font-size:13px;color:var(--muted)">
                    {gettext("No sequences exist yet. An admin opens a workflow that sends emails to the members, and it is a sequence here.")}
                  </p>
                <% enrollable(@sequences) == [] -> %>
                  <p id="sequences-none-active" style="font-size:13px;color:var(--muted)">
                    {gettext("No sequence is active and has a workflow, so there is none to enroll a contact in.")}
                  </p>
                <% true -> %>
                  <form phx-submit="find_contact" id="find-contact" role="search" style="display:flex;gap:8px;align-items:flex-end;flex-wrap:wrap;margin-bottom:10px">
                    <label style="display:flex;flex-direction:column;gap:4px;font-size:12px;font-weight:600">
                      {gettext("Find a contact by name or email address")}
                      <input type="search" name="text" id="find-contact-text" value={@found.text} autocomplete="off" maxlength="200" required style="min-width:260px" />
                    </label>
                    <.button type="submit">{gettext("Find")}</.button>
                  </form>
                  <p :if={found_text(@found)} id="find-contact-result" role="status" style="margin:0 0 10px;font-size:12px">
                    {found_text(@found)}
                    <.button :if={@found.next} id="find-further" phx-click="find_further">{gettext("Look further")}</.button>
                  </p>
                  <form id="enroll-form" phx-submit="enroll" phx-change="choose" style="display:flex;gap:8px;align-items:flex-end;flex-wrap:wrap">
                    <label style="display:flex;flex-direction:column;gap:4px;font-size:12px;font-weight:600">
                      {gettext("Sequence")}
                      <select name="sequence_id" id="enroll-sequence" required style="min-width:200px">
                        <option :for={s <- enrollable(@sequences)} value={s.id} selected={s.id == @chosen.sequence_id}>{name(s, @workflows)}</option>
                      </select>
                    </label>
                    <label style="display:flex;flex-direction:column;gap:4px;font-size:12px;font-weight:600">
                      {gettext("Contact")}
                      <select name="person_id" id="enroll-person-id" required style="min-width:260px">
                        <option :if={@found.contacts == []} value="">{gettext("Find a contact first")}</option>
                        <option :for={c <- @found.contacts} value={c.id} selected={c.id == @chosen.person_id}>{contact_text(c)}</option>
                      </select>
                    </label>
                    <.button variant="primary" type="submit">{gettext("Enroll contact")}</.button>
                  </form>
                  <div
                    :if={@enroll_notice}
                    id="sequences-enroll-notice"
                    role="status"
                    style="margin-top:8px;font-size:12px;line-height:1.5"
                    class={notice_class(@enroll_notice)}
                  >
                    {notice_text(@enroll_notice)}
                  </div>
                <% end %>
              </div>

              <%!-- Sequences list --%>
              <section id="sequences-list">
                <h3 style="margin:0 0 8px;font-size:13px;font-weight:600">{gettext("Sequences")}</h3>
                <%= cond do %>
                  <% :sequences in @read_errors -> %>
                    <.error_state body={Guard.message()} retry_event="retry_load" />
                  <% @sequences == [] -> %>
                    <.empty_state class="sequences-empty" icon="✦" title={gettext("No sequences yet.")} />
                  <% true -> %>
                  <.data_table>
                    <:head>
                      <th style="width:50%">{gettext("Sequence")}</th>
                      <th style="width:25%">{gettext("Status")}</th>
                      <th style="width:25%">{gettext("Steps")}</th>
                    </:head>
                    <tr :for={s <- @sequences} class="sequence-row" id={"sequence-#{s.id}"}>
                      <td style="font-weight:500;color:var(--ink)">
                        {name(s, @workflows)}<a
                          :if={s.workflow_id && Live.mounted_path(@samen_mount)}
                          href={Live.runs_path(@samen_mount, @org_id, s.workflow_id)}
                          class="sequence-workflow"
                          style="margin-left:8px;font-size:12px;font-weight:400"
                          aria-label={gettext("Runs of %{name}", name: name(s, @workflows))}
                        >{gettext("runs")}</a>
                      </td>
                      <td>
                        <.pill variant={sequence_status_variant(s.status)}>{Samen.UI.Names.name(s.status)}</.pill>
                        <span class="sequence-door" style="font-size:12px;color:var(--muted)">{door(s, @workflows, @read_errors)}</span>
                      </td>
                      <td style="font-size:12px;color:var(--muted)">{workflow_steps(@workflows[s.workflow_id])}</td>
                    </tr>
                  </.data_table>
                  <.list_cut shown={@sequences} />
                <% end %>
              </section>

              <%!-- The enrollments of the past + the status of each of their emails --%>
              <section :if={@enrollments != [] or :enrollments in @read_errors} id="enrollments-list">
                <h3 style="margin:0 0 8px;font-size:13px;font-weight:600">{gettext("Earlier enrollments")}</h3>
                <p style="margin:0 0 8px;font-size:12px;color:var(--muted)">
                  {gettext("Contacts who went through a sequence before a workflow sent its emails. Nothing changes them any more.")}
                </p>
                <%= cond do %>
                  <% :enrollments in @read_errors or :step_sends in @read_errors -> %>
                    <.error_state body={Guard.message()} retry_event="retry_load" />
                  <% true -> %>
                  <.data_table>
                    <:head>
                      <th style="width:22%">{gettext("Contact")}</th>
                      <th style="width:23%">{gettext("Sequence")}</th>
                      <th style="width:15%">{gettext("Step")}</th>
                      <th style="width:20%">{gettext("Enrollment")}</th>
                      <th style="width:20%">{gettext("Send status")}</th>
                    </:head>
                    <tr :for={e <- @enrollments} class="enrollment-row" id={"enrollment-#{e.id}"}>
                      <td class="enrollment-contact" style="font-size:12px;color:var(--muted)">{person_chip(e.person_id)}</td>
                      <td style="font-size:12px;color:var(--muted)">{sequence_name(@enrolled_in, @workflows, e.sequence_id)}</td>
                      <td style="font-size:12px;color:var(--muted)">{e.current_step}</td>
                      <td>
                        <.pill variant={enrollment_status_variant(e.status)}>{enrollment_status_label(e)}</.pill>
                      </td>
                      <td class="enrollment-send-status">
                        <%= for send <- current_and_past_sends(@step_sends, e) do %>
                          <.pill variant={step_status_variant(send.status)}>
                            <span class="step-send-label">{step_status_label(send.status)}</span>
                          </.pill>
                          <span :if={step_reason(send)} class="step-send-reason" style="font-size:12px;color:var(--muted)">{step_reason(send)}</span>
                        <% end %>
                        <span
                          :if={current_and_past_sends(@step_sends, e) == []}
                          class="step-send-label"
                          style="font-size:12px;color:var(--muted)"
                        >
                          {no_send_label()}
                        </span>
                      </td>
                    </tr>
                  </.data_table>
                  <.list_cut shown={@enrollments} />
                <% end %>
              </section>

              <div id="sequences-honesty-note" style="font-size:11px;color:var(--muted);line-height:1.5">
                {gettext("Send status is the real per-step outcome — a step is shown \"Delivered\" only when a configured provider genuinely accepted it. A keyless/blocked/failed step is never faked as sent.")}
              </div>
            </div>
          <% end %>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- pure presentation helpers (tested + sabotage-targeted) ------------------

  defp sequence_status_variant(:active), do: "ok"
  defp sequence_status_variant(:draft), do: "mut"
  defp sequence_status_variant(:archived), do: "mut"
  defp sequence_status_variant(_), do: "mut"

  # Where an enrollment stopped.
  @doc false
  def enrollment_status_label(%{status: :paused, paused_reason: reason}) when not is_nil(reason),
    do: gettext("Paused (%{reason})", reason: reason)

  def enrollment_status_label(%{status: :paused}), do: gettext("Paused")
  def enrollment_status_label(%{status: :active}), do: gettext("Active")
  def enrollment_status_label(%{status: :completed}), do: gettext("Completed")
  def enrollment_status_label(%{status: :stopped}), do: gettext("Stopped")
  def enrollment_status_label(%{status: :blocked}), do: gettext("Blocked")
  def enrollment_status_label(%{status: other}), do: Samen.UI.Names.name(other)

  defp enrollment_status_variant(:active), do: "ok"
  defp enrollment_status_variant(:completed), do: "ok"
  defp enrollment_status_variant(:paused), do: "warn"
  defp enrollment_status_variant(:blocked), do: "bad"
  defp enrollment_status_variant(:stopped), do: "bad"
  defp enrollment_status_variant(_), do: "mut"

  # THE honesty chokepoint. ONLY a genuine :delivered — a configured provider truly
  # returned {:ok, _} (Invariant D1) — reads as "Delivered". Every other outcome renders
  # its honest, non-delivered status. A keyless send is :blocked here, NEVER faked sent.
  # Pinned by the honesty test + sabotage patch 168 (flipping :blocked → "Delivered" flips it).
  @doc false
  def step_status_label(:delivered), do: gettext("Delivered")
  def step_status_label(:queued), do: gettext("Queued")
  def step_status_label(:handed_to_provider), do: gettext("Being sent")
  def step_status_label(:blocked), do: gettext("Blocked")
  def step_status_label(:suppressed), do: gettext("Suppressed")
  def step_status_label(:failed), do: gettext("Not known whether it arrived")
  def step_status_label(:skipped), do: gettext("Skipped")
  def step_status_label(other), do: Samen.UI.Names.name(other)

  # Why, in words. An old blocked row has no reason; there was only this one then.
  @doc false
  def step_reason(%{status: :blocked, reason: nil}), do: step_reason(%{status: :blocked, reason: :mail_not_configured})
  def step_reason(%{reason: nil}), do: nil
  def step_reason(%{reason: :mail_not_configured}), do: gettext("No sender configured")
  def step_reason(%{reason: :provider_without_headers}), do: gettext("The email provider cannot carry the unsubscribe header")
  def step_reason(%{reason: :unsubscribe_not_set_up}), do: gettext("The page to unsubscribe is not set up")
  def step_reason(%{reason: :sender_not_verified}), do: gettext("The sender address is not verified")
  def step_reason(%{reason: :sender_invalid}), do: gettext("The sender address is not valid")
  def step_reason(%{reason: :suite_off}), do: gettext("Outreach is switched off")
  def step_reason(%{reason: :no_contact_resource}), do: gettext("This app does not say who its contacts are")
  def step_reason(%{reason: :suppression_list}), do: gettext("The contact wants no emails, or an earlier one bounced")
  def step_reason(%{reason: :contact_removed}), do: gettext("The contact was removed")
  def step_reason(%{reason: :no_address}), do: gettext("The contact has no email address")
  def step_reason(%{reason: :provider_error}), do: gettext("The email provider gave an error")
  def step_reason(%{reason: :interrupted}), do: gettext("The server stopped while it was being sent")
  def step_reason(%{reason: other}), do: Samen.UI.Names.name(other)

  defp step_status_variant(:delivered), do: "ok"
  defp step_status_variant(:queued), do: "mut"
  defp step_status_variant(:blocked), do: "bad"
  defp step_status_variant(:suppressed), do: "warn"
  defp step_status_variant(:failed), do: "bad"
  defp step_status_variant(:skipped), do: "mut"
  defp step_status_variant(_), do: "mut"

  # The step sends for this enrollment, oldest step first (bounded by the read).
  defp current_and_past_sends(step_sends, enrollment) do
    step_sends
    |> Map.get(enrollment.id, [])
    |> Enum.sort_by(& &1.step_index)
  end

  # An enrollment that ended before its first email.
  defp no_send_label, do: gettext("No email was sent")

  # person_id is an OPAQUE uuid (no PII). Render a short, stable, non-secret chip — the
  # SAME posture the CRM dashboard leaderboard renders Task.owner_id. NEVER a vault read.
  defp person_chip(person_id) when is_binary(person_id), do: gettext("Contact %{id}", id: String.slice(person_id, 0, 8))
  defp person_chip(other), do: to_string(other)

  defp found_text(%{text: "", error: nil}), do: nil
  defp found_text(%{error: error}) when error != nil, do: error
  defp found_text(%{contacts: [], next: nil}), do: gettext("No contact has this name or address.")
  defp found_text(%{contacts: []}), do: gettext("Not among the contacts looked at so far.")
  defp found_text(%{more?: true, contacts: contacts}), do: gettext("More than %{count} contacts match. Write more of the name, or choose one below.", count: length(contacts))
  defp found_text(%{contacts: contacts}), do: gettext("%{count} found. Choose one below.", count: length(contacts))

  # Two contacts can have one name: the address, or the start of the id, tells them apart.
  defp contact_text(contact) do
    name = FieldValue.full_name(contact.full_name, contact.display_name)

    case FieldValue.email(contact.emails) do
      "—" -> "#{name} (#{String.slice(contact.id, 0, 8)})"
      address -> "#{name}, #{address}"
    end
  end

  # Only an active one with a workflow takes a contact.
  defp enrollable(sequences), do: Enum.filter(sequences, &(&1.status == :active and &1.workflow_id != nil))

  defp name(sequence, workflows), do: with(%{name: name} <- workflows[sequence.workflow_id], do: name, else: (_ -> sequence.name))

  defp door(%{workflow_id: nil}, _workflows, _errors), do: gettext("no workflow; takes no contacts")
  defp door(%{status: status}, _workflows, _errors) when status != :active, do: gettext("only admins start it")

  defp door(%{workflow_id: id}, workflows, errors) do
    case workflows[id] do
      %{status: :active, disabled_by_operator_at: nil} -> gettext("a workflow; members enroll contacts")
      nil -> if :workflows in errors, do: gettext("a workflow that could not be read right now"), else: gettext("its workflow is not there")
      _stopped -> gettext("its workflow is stopped")
    end
  end

  defp workflow_steps(nil), do: "—"

  defp workflow_steps(workflow) do
    steps = List.wrap(workflow.steps)
    gettext("%{steps} step(s), %{emails} email(s)", steps: length(steps), emails: Enum.count(steps, &(&1["kind"] == "email")))
  end

  defp sequence_name(sequences, workflows, sequence_id) do
    case sequences[sequence_id] do
      nil -> "—"
      seq -> name(seq, workflows)
    end
  end

  defp notice_class({:ok, _}), do: "enroll-notice-ok"
  defp notice_class({:error, _}), do: "enroll-notice-error"
  defp notice_text({_kind, text}), do: text
end
