defmodule Samen.Web.Onboarding.WizardLive do
  @moduledoc false
  # The framework FIRST-RUN ONBOARDING WIZARD (ADR-035 §5 A8; spec §WS-A A8;
  # T08). Mounted at `/onboarding` by `Samen.Web.Router.samen_onboarding_routes/2`
  # — tenant plane (ADR-035 §6: own-org writes only), re-entrant, entered after
  # first verified sign-in.
  #
  # Three framework steps, every generated app inherits the SAME seam:
  #
  #   1. **Org naming** — writes `Org.name` (`Samen.Web.Onboarding.name_org/4`).
  #   2. **Plan selection** — the WS-B billing HOOK
  #      (`Samen.Web.Onboarding.plan_choices/2`): renders real choices when a
  #      host wires `Mount.label(mount, :plan_labels, {mod, fun, args})`, else
  #      the HONEST `no_plans_copy/0` empty state — never a fabricated plan
  #      list (INV-4 spirit).
  #   3. **Teammate invite** — the A5 surface embedded: this LiveView calls
  #      `Samen.Web.Settings.Invitations.create/4`, the SAME engine
  #      `InvitationsLive` calls. No invite logic is reinvented here.
  #
  # Every step is SKIPPABLE — the wizard's job is to offer a good default path,
  # never to block first use. Each step's write lands immediately (org name /
  # plan / invitation rows are ordinary per-org persisted state, not held in
  # wizard-local memory), so leaving mid-wizard loses nothing already
  # submitted.
  #
  # Completing (`"finish"`) calls `Samen.Web.Onboarding.complete!/3`, which
  # sets the Tier-0 `Org.onboarded_at` marker. On any LATER visit `load/3`
  # re-checks `Onboarding.needed?/3` off that same column and renders the
  # "already set up" card instead of the step forms — the wizard never
  # re-traps (ADR-035 §5 A8's own moduledoc). Completing lands the actor on
  # the plane's landing view in a real host wiring, where the existing
  # `Samen.Web.FirstRun` "no data yet" checklist takes over — complementary,
  # not duplicated (ADR-035 §5 A8).
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Onboarding
  alias Samen.Web.Settings.Invitations
  alias Samen.Web.Settings.Reads
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)

    {:ok,
     socket
     |> assign(step: :org, org_error: nil, invite_error: nil, invited?: false, samen_session: session)
     |> LoadOnce.mounted(session, {org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    user_id = Samen.Web.Settings.Reads.reresolve_user(socket, params, org_id)

    socket =
      socket
      # T110 — a no-JS Skip is a plain GET `<.link patch>` and each Continue POST
      # redirects back with `&step=<next>`, so the STEP is URL-driven on the
      # no-JS path. When absent (the JS `phx-submit` path, which assigns step
      # in-place) the existing socket step stands — both postures coexist.
      |> assign(onboarding_path: onboarding_path(uri))
      |> assign(return_to: return_path(uri))
      |> LoadOnce.params({org_id, user_id}, &load(&1, org_id, user_id))
      |> maybe_put_step(params)
      |> maybe_put_flags(params)

    {:noreply, socket}
  end

  defp maybe_put_step(socket, params) do
    case parse_step(Map.get(params, "step")) do
      nil -> socket
      step -> assign(socket, step: step)
    end
  end

  defp parse_step("org"), do: :org
  defp parse_step("plan"), do: :plan
  defp parse_step("invite"), do: :invite
  defp parse_step(_), do: nil

  # The NON-secret status flags `Samen.Web.Onboarding.WizardController` redirects
  # back with after a no-JS POST (no credential ever rides these).
  defp maybe_put_flags(socket, params) do
    socket
    |> then(fn s -> if params["invited"] == "1", do: assign(s, invited?: true), else: s end)
    |> then(fn s -> if params["invite_error"] == "1", do: assign(s, invite_error: invite_refused_copy()), else: s end)
    |> then(fn s -> if params["invite_error"] == "unavailable", do: assign(s, invite_error: invite_unavailable_copy()), else: s end)
    |> then(fn s ->
      case Invitations.code_message(params["invite_error"]) do
        nil -> s
        message -> assign(s, invite_error: message)
      end
    end)
    |> then(fn s -> if params["finish_error"] == "1", do: assign(s, invite_error: finish_refused_copy()), else: s end)
    |> then(fn s -> if params["error"] == "1", do: assign(s, org_error: gettext("Could not save — try again.")), else: s end)
  end

  defp onboarding_path(uri) do
    case URI.parse(uri).path do
      nil -> "/onboarding"
      path -> path
    end
  end

  defp invite_refused_copy,
    do: gettext("Invite refused (admin role required, verified account required, or the invited role outranks yours).")

  # The membership lookup or the write itself FAILED (not a refusal): say so, value-free.
  defp invite_unavailable_copy, do: gettext("Couldn't send that invitation right now. Nothing was sent — try again.")

  @doc false
  def load(socket, org_id, user_id) do
    mount = socket.assigns.samen_mount

    socket =
      socket
      |> assign_new(:step, fn -> :org end)
      |> assign(org_id: org_id, user_id: user_id, return_to: Map.get(socket.assigns, :return_to))

    if is_nil(org_id) do
      socket
      |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
      |> assign(complete?: false, org: nil, org_form: blank_org_form(), plan_choices: :not_configured, load_error: nil)
    else
      # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`). A denial or a failed lookup is
      # a STATE of the page: the org is not read and nothing can be written.
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> load_org(socket, mount, org_id, socket.assigns.acting_scope)
        {:refused, socket} -> load_refused(socket)
      end
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, user_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket)

  defp load_refused(socket),
    do: assign(socket, complete?: false, org: nil, org_form: blank_org_form(), plan_choices: :not_configured, load_error: nil, invited?: false)

  defp load_org(socket, mount, org_id, scope) do
    # A FAILED org read is the error state (retry): it must never read as "You're all set".
    # `complete?` is derived from THIS read — not from a second one (`Onboarding.needed?/3`
    # fails safe to "not needed" on a read error, right for the offer probe but a false
    # "complete" here, and a second read could fail on its own after this one succeeded).
    case Onboarding.org_result(mount, scope, org_id) do
      {:error, :unavailable} ->
        assign(socket,
          complete?: false,
          org: nil,
          org_form: blank_org_form(),
          plan_choices: :not_configured,
          load_error: Samen.Web.Reads.Guard.message()
        )

      result ->
        org =
          case result do
            {:ok, org} -> org
            {:error, _} -> nil
          end

        assign(socket,
          complete?: complete?(org),
          org: org,
          org_form: org_form(org),
          plan_choices: Onboarding.plan_choices(mount, org_id),
          load_error: nil
        )
    end
  end

  # Only a loaded org carrying `onboarded_at` is complete. An unknown / cross-org org keeps the
  # offer-probe's fail-safe ("not needed", as `Onboarding.needed?/3`): no wizard for an org that
  # is not ours to set up. (A FAILED read never gets here — it is the error state above.)
  defp complete?(nil), do: true
  defp complete?(%{onboarded_at: nil}), do: false
  defp complete?(_org), do: true

  @impl true
  TenantActor.refuse_events(["name_org", "select_plan", "invite", "finish"])

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  # Every write of the wizard (name the workspace, choose a plan, invite a teammate, finish setup) is an ADMIN's (the kernel's
  # `Org` update and `Invitation` create policies); the handler checks the role the guard resolved for THIS event.
  def handle_event(event, params, socket) when event in ["name_org", "select_plan", "invite", "finish"] do
    if TenantActor.admin?(socket),
      do: admin_event(event, params, socket),
      else: {:noreply, refuse_admin(socket, event)}
  end

  # -- step 1: org naming ------------------------------------------------------

  defp admin_event("name_org", %{"org" => %{"name" => name}}, socket) do
    %{samen_mount: mount, org_id: org_id, user_id: user_id} = socket.assigns
    name = String.trim(name || "")

    case Onboarding.name_org(mount, actor_scope(socket), org_id, name) do
      {:ok, _org} ->
        {:noreply, socket |> assign(step: :plan, org_error: nil) |> load(org_id, user_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, org_error: gettext("Could not save the workspace name — try a shorter one."))}
    end
  end

  # NOTE (T110): the old `skip_org`/`skip_plan` `phx-click` handlers are gone —
  # Skip is now a plain GET `<.link patch>` to the next step (works no-JS, F2),
  # handled by `handle_params/3`'s `&step=` reading. Advancing a step never
  # writes, so a Skip needs no server event at all.

  # -- step 2: plan selection (the WS-B hook) ----------------------------------

  defp admin_event("select_plan", %{"plan" => %{"key" => key}}, socket) do
    %{samen_mount: mount, org_id: org_id, user_id: user_id} = socket.assigns

    case Onboarding.select_plan(mount, actor_scope(socket), org_id, key) do
      {:ok, _org} -> {:noreply, socket |> assign(step: :invite) |> load(org_id, user_id)}
      {:error, :forbidden} -> {:noreply, assign(socket, org_error: gettext("Only the workspace owner can choose a plan."))}
      {:error, :already_onboarded} -> {:noreply, assign(socket, org_error: gettext("Setup is already complete — plan changes are made in billing."))}
      {:error, _reason} -> {:noreply, assign(socket, org_error: gettext("Could not save the plan selection."))}
    end
  end

  # -- step 3: teammate invite (the A5 surface, embedded) ----------------------

  defp admin_event("invite", %{"invitation" => params}, socket) do
    # A deployment that sends no mail shows no invitation form, and the event does nothing.
    if Samen.Delivery.MailDeclaredNone.declared?(), do: {:noreply, socket}, else: send_invite(params, socket)
  end

  defp admin_event("finish", _params, socket) do
    %{samen_mount: mount, org_id: org_id, user_id: user_id} = socket.assigns

    case Onboarding.complete!(mount, actor_scope(socket), org_id) do
      {:ok, _org} -> {:noreply, load(socket, org_id, user_id)}
      {:error, _reason} -> {:noreply, assign(socket, invite_error: finish_refused_copy())}
    end
  end

  defp send_invite(params, socket) do
    %{samen_mount: mount, org_id: org_id, user_id: user_id, samen_session: session} = socket.assigns

    with {:ok, membership} <- membership(mount, socket.assigns.acting_scope, org_id, user_id),
         scope <- invite_scope(user_id, org_id, membership.role, verified?(mount, session)),
         {:ok, _invitation, _raw_token} <-
           Invitations.create(mount, scope, Map.get(params, "email", ""), Map.get(params, "role", "member")) do
      {:noreply, assign(socket, invited?: true, invite_error: nil)}
    else
      {:error, :not_found} ->
        {:noreply, assign(socket, invite_error: gettext("No membership in context — cannot invite."))}

      # The lookup / write itself failed (an outage, not a refusal): nothing was sent.
      {:error, :unavailable} ->
        {:noreply, assign(socket, invite_error: invite_unavailable_copy())}

      {:error, reason} ->
        {:noreply, assign(socket, invite_error: Invitations.cause_message(reason) || invite_refused_copy())}
    end
  end

  # -- private -------------------------------------------------------------

  defp finish_refused_copy, do: gettext("Only a workspace admin can finish setup.")

  defp refuse_admin(socket, event) when event in ["invite", "finish"], do: assign(socket, invite_error: admin_required_copy(event))
  defp refuse_admin(socket, event), do: assign(socket, org_error: admin_required_copy(event))

  defp admin_required_copy("invite"), do: invite_refused_copy()
  defp admin_required_copy("finish"), do: finish_refused_copy()
  defp admin_required_copy(_event), do: gettext("Only a workspace admin can set up the workspace.")

  defp blank_org_form, do: to_form(%{"name" => ""}, as: :org)
  defp org_form(nil), do: blank_org_form()
  defp org_form(%{name: name}), do: to_form(%{"name" => name || ""}, as: :org)

  # The person's own membership row, read with the acting scope.
  defp membership(mount, scope, org_id, user_id) when is_binary(org_id) and is_binary(user_id),
    do: Reads.current_membership_result(mount, scope, user_id, org_id)

  defp membership(_mount, _scope, _org_id, _user_id), do: {:error, :not_found}

  # The own-org actor for the org-naming/plan-selection/completion writes. `Org.:update` needs
  # an admin+ role (`Samen.Scopes.Identity.Blueprint.define_org/6`), so the scope carries the
  # caller's REAL membership role — a hardcoded `:member` would be refused for everyone. No
  # membership in context → no role → the policy refuses (fail closed).
  defp actor_scope(%{assigns: %{samen_mount: mount, org_id: org_id, user_id: user_id, acting_scope: acting}}) do
    role =
      case membership(mount, acting, org_id, user_id) do
        {:ok, %{role: role}} -> role
        _ -> nil
      end

    %Samen.Scope{actor: %{id: user_id, org_id: org_id, role: role, kind: :tenant, plane: :tenant, verified?: true}}
  end

  # The SAME "real inviter authority" scope `InvitationsLive` builds — carries
  # the caller's REAL membership role so the `Invitation.:create` rank-ceiling
  # policy sees genuine authority, not a hardcoded `:member`.
  defp invite_scope(user_id, org_id, role, verified?) do
    %Samen.Scope{
      actor: %{id: user_id, org_id: org_id, role: role, kind: :tenant, plane: :tenant, verified?: verified?}
    }
  end

  defp verified?(mount, session) do
    session_mod = Mount.resource(mount, Session)

    case Samen.Web.Auth.resolve_principal(session, %{session: session_mod}) do
      {:ok, %{credential_id: credential_id}} ->
        case Ash.get(Mount.resource(mount, Credential), credential_id, authorize?: false) do
          {:ok, %{verified_at: v}} -> not is_nil(v)
          _ -> false
        end

      _ ->
        not Samen.Web.CurrentOrg.tenant_gate_armed?(mount)
    end
  rescue
    _ -> not Samen.Web.CurrentOrg.tenant_gate_armed?(mount)
  end

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:org_error, fn -> nil end)
      |> assign_new(:invite_error, fn -> nil end)
      |> assign_new(:invited?, fn -> false end)
      |> assign_new(:onboarding_path, fn -> "/onboarding" end)
      |> assign_new(:samen_acting_as, fn -> false end)
      |> assign_new(:load_error, fn -> nil end)

    ~H"""
    <div id="onboarding" class="wrap" style="max-width:480px;margin:60px auto">
      <%= cond do %>
        <% is_nil(@org_id) -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Setup")} nothing={gettext("there is no setup to show")} />
        <% @load_error != nil -> %>
          <.error_state class="onboarding-error" body={@load_error} retry_event="retry_load" />
        <% @complete? -> %>
          <div id="onboarding-already-done" class="card" style="padding:28px 24px">
            <h2 style="margin:0 0 4px">{gettext("You're all set")}</h2>
            <p style="margin:0 0 16px;color:var(--muted)">
              {gettext("Setup is already complete for %{name} — nothing left to do here.", name: CurrentOrg.name(@samen_mount, @org_id))}
            </p>
            <.link
              navigate={tenant_landing_href(@samen_mount, @org_id)}
              id="onboarding-goto-workspace"
              class="btn primary"
              style="text-decoration:none"
            >
              {gettext("Go to your workspace →")}
            </.link>
          </div>
        <% true -> %>
          <div id="onboarding-wizard" class="card" style="padding:28px 24px">
            <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />
            <h2 style="margin:0 0 4px">{gettext("Set up your workspace")}</h2>
            <p style="margin:0 0 18px;color:var(--muted)">{gettext("Three quick steps — skip any of them.")}</p>

            <div :if={@step == :org} id="onboarding-step-org">
              <p :if={@org_error} id="onboarding-org-error" style="color:#B91C1C">{@org_error}</p>
              <.simple_form
                for={@org_form}
                id="onboarding-org-form"
                action={"#{@onboarding_path}/name_org"}
                method="post"
                phx-submit="name_org"
              >
                <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
                <input type="hidden" name="org_id" value={@org_id} />
                <input type="hidden" name="user_id" value={@user_id} />
                <.form_field field={@org_form[:name]} label={gettext("Workspace name")} required />
                <:actions>
                  <.button type="submit" variant="primary" id="onboarding-org-submit">{gettext("Continue")}</.button>
                  <.link patch={step_link(@onboarding_path, @org_id, @user_id, "plan")} id="onboarding-org-skip" class="btn">
                    {gettext("Skip")}
                  </.link>
                </:actions>
              </.simple_form>
            </div>

            <div :if={@step == :plan} id="onboarding-step-plan">
              <p :if={@org_error} id="onboarding-plan-error" style="color:#B91C1C">{@org_error}</p>
              <%= case @plan_choices do %>
                <% {:ok, choices} -> %>
                  <form
                    id="onboarding-plan-form"
                    action={"#{@onboarding_path}/plan"}
                    method="post"
                    phx-submit="select_plan"
                    style="margin-bottom:12px"
                  >
                    <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
                    <input type="hidden" name="org_id" value={@org_id} />
                    <input type="hidden" name="user_id" value={@user_id} />
                    <fieldset style="border:0;padding:0">
                      <legend style="font-weight:600;font-size:13px">{gettext("Choose a plan")}</legend>
                      <div :for={c <- choices} style="margin:6px 0">
                        <label>
                          <input type="radio" name="plan[key]" value={c.key} id={"onboarding-plan-#{c.key}"} required />
                          {c.label}
                        </label>
                      </div>
                    </fieldset>
                    <.button type="submit" variant="primary" id="onboarding-plan-submit">{gettext("Continue")}</.button>
                  </form>
                <% :not_configured -> %>
                  <p id="onboarding-plan-empty" style="color:var(--muted)">{Onboarding.no_plans_copy()}</p>
              <% end %>
              <.link patch={step_link(@onboarding_path, @org_id, @user_id, "invite")} id="onboarding-plan-skip" class="btn">
                {gettext("Skip")}
              </.link>
            </div>

            <div :if={@step == :invite} id="onboarding-step-invite">
              <p :if={@invited?} id="onboarding-invite-sent" style="color:#15803D">
                {gettext("Invite sent — we've emailed them a link to join.")}
              </p>
              <p :if={@invite_error} id="onboarding-invite-error" style="color:#B91C1C">{@invite_error}</p>

              <p :if={Samen.Delivery.MailDeclaredNone.declared?()} id="onboarding-invite-no-mail" style="color:var(--muted)">
                {Samen.Delivery.MailDeclaredNone.notice()} <.sentence text={gettext("The administrator adds a person with the server command <code>member.add</code>.")} />
              </p>
              <form
                :if={not Samen.Delivery.MailDeclaredNone.declared?()}
                id="onboarding-invite-form"
                action={"#{@onboarding_path}/invite"}
                method="post"
                phx-submit="invite"
                style="margin-bottom:16px"
              >
                <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
                <input type="hidden" name="org_id" value={@org_id} />
                <input type="hidden" name="user_id" value={@user_id} />
                <fieldset style="border:0;padding:0">
                  <legend style="font-weight:600;font-size:13px">{gettext("Invite a teammate")}</legend>
                  <input type="email" name="invitation[email]" placeholder="teammate@example.com" required id="onboarding-invite-email" />
                  <select name="invitation[role]" id="onboarding-invite-role">
                    <option value="member" selected>{gettext("member")}</option>
                    <option value="admin">{gettext("admin")}</option>
                    <option value="viewer">{gettext("viewer")}</option>
                  </select>
                  <.button type="submit" variant="primary" id="onboarding-invite-submit">{gettext("Send invite")}</.button>
                </fieldset>
              </form>

              <form action={"#{@onboarding_path}/finish"} method="post" phx-submit="finish" id="onboarding-finish-form">
                <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
                <input type="hidden" name="org_id" value={@org_id} />
                <input type="hidden" name="user_id" value={@user_id} />
                <.button type="submit" variant="primary" id="onboarding-finish">{gettext("Finish setup")}</.button>
              </form>
            </div>
          </div>
      <% end %>
      <div style="margin-top:14px"><.sign_out_form mount={@samen_mount} /></div>
    </div>
    """
  end

  defp step_link(path, org_id, user_id, step),
    do: "#{path}?org=#{org_id}&user=#{user_id}&step=#{step}"

  # PP-7 (Batch 3 NAV-REACHABILITY) — the ONLY change this "already set up" card gets: a
  # REAL `<.link>` into the tenant's own workspace. Reads the SAME `:tenant_landing` mount
  # label `Samen.Web.Auth.SessionController.finish_login/5`'s fallback now reads (driftwood
  # wires it to `"/broker"`, its `tenant_landing:` operator label already names — see
  # `driftwood/lib/driftwood_web/router.ex`); a host that wires nothing gets the neutral `"/"`
  # framework default (never a dead end either way — worst case is the framework root, not
  # this card's previous ZERO links). Plain `?org=` query threading — no new session write.
  defp tenant_landing_href(mount, org_id) do
    path = Mount.label(mount, :tenant_landing, "/")
    if is_binary(org_id) and org_id != "", do: "#{path}?org=#{org_id}", else: path
  end
end
