defmodule Samen.Web.Settings.ProfileLive do
  @moduledoc """
  The framework PROFILE settings LiveView (WS-E E5.1; ADR-029; AC-G18-2) — mounted at
  `/settings` (+ `/settings/profile`) by `Samen.Web.Router.samen_settings_routes/3`.
  Zero authored settings LiveViews per vertical.

  ## The masking watch-list surface — profile self-edit of own vaulted PII

  A user edits their OWN `full_name`/`emails`/`handle`. The edit is submitted through
  `Samen.Web.Settings.Profile.update/4`, which routes the write through the governed
  `User` update action — `Samen.Pii.WriteGuard` + `Samen.Vault.Change`:

    * **tenant plane** — the write is permitted and vault-routed (`vt_*` at rest);
    * **operator plane (impersonation)** — `WriteGuard` REFUSES a plaintext PII write.
      The kit `form_field/1` ALSO renders a `%Masked{}` value read-only with NO `name`
      (so the masked field cannot even submit) — the render half of the guarantee — and
      the write path is the enforcement half. Sabotaging the chokepoint FAILS the
      per-plane vault red-path (`profile_masking_test.exs` · RP-ST-1).

  Auth is host-owned: the current user is resolved via
  `Samen.Web.Settings.Reads.current_user_id/3` (param → session → host mount label),
  never invented by the framework.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Web.Settings.LanguageForms

  import Samen.UI
  import LanguageForms, only: [language_forms: 1]
  import Samen.Web.Settings.Live, only: [settings_sidebar: 1, operator_plane?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Masked
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Outcome
  alias Samen.Web.Settings.Profile
  alias Samen.Web.Settings.Reads
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)

    {:ok, socket |> assign(return_to: nil, flash_ok: nil, notices: %{}) |> LoadOnce.mounted(session, {org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    user_id = Samen.Web.Settings.Reads.reresolve_user(socket, params, org_id)

    {:noreply,
     socket
     |> assign(return_to: return_path(uri), notices: Map.new([:language, :time_zone], &{&1, Outcome.code(socket, &1, org_id, params)}))
     |> LoadOnce.params({org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @doc false
  def load(socket, org_id, user_id) do
    mount = socket.assigns.samen_mount
    assigns = %{
      org_id: org_id,
      user_id: user_id,
      user: nil,
      org_defaults: nil,
      form: blank_form(),
      load_error: nil,
      acting_role: nil,
      acting_scope: nil,
      actor_state: :ok
    }

    socket = assign(socket, assigns)

    cond do
      is_nil(org_id) or is_nil(user_id) ->
        socket

      true ->
        # ADR-045 §4.4 — the person's RESOLVED membership role (`Samen.Web.TenantActor`), never the
        # synthetic scope's fixed `:member`. No active membership is a denied state, a failed lookup
        # an error state; neither reads anything.
        case TenantActor.assign_actor(socket, org_id) do
          {:ok, socket} ->
            scope = socket.assigns.acting_scope
            # On an armed host the person is the RESOLVED actor (one principal for the org and the role); the
            # `user_id` the mount derived from the session keys is only the disarmed dev posture's answer.
            user_id = if Map.get(scope.actor, :resolved), do: scope.actor.id, else: user_id
            socket = assign(socket, acting_role: scope.actor.role, user_id: user_id)

            # A FAILED read is the error state (retry), never "No user in context".
            case Reads.get_user_result(mount, scope, user_id) do
              {:ok, user} -> assign(socket, user: user, form: profile_form(user), org_defaults: LanguageForms.of_organization(mount, scope, org_id))
              {:error, :not_found} -> socket
              {:error, :unavailable} -> assign(socket, load_error: Samen.Web.Reads.Guard.message())
            end

          # Denied or unavailable: the refused card (`actor_lost/1`), no profile.
          {:refused, socket} ->
            socket
        end
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): no
  # profile (name, email, handle) and no form built from it is kept.
  @doc false
  def actor_lost(socket), do: assign(socket, user: nil, form: blank_form(), load_error: nil, acting_role: nil)

  @impl true
  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  # "save" is refused while nobody is acting; "retry_load" must still work from the unavailable state.
  TenantActor.refuse_events(["save"])

  # No acting scope (nobody was resolved: no org, no user) is a refusal, never a scope rebuilt with a nil role that
  # would fall back to `:member`.
  def handle_event("save", _params, %{assigns: %{acting_scope: nil}} = socket),
    do: {:noreply, assign(socket, flash_ok: nil, save_error: gettext("This change was refused: nobody is signed in to this workspace."))}

  def handle_event("save", %{"profile" => params}, socket) do
    %{samen_mount: mount, org_id: org_id, user_id: user_id, acting_scope: acting} = socket.assigns
    # The acting scope carries the SESSION-resolved user (`user_id` was resolved by `Reads.current_user_id/3` /
    # `reresolve_user/3`); `Profile.update/4` refuses a scope whose actor is not that user.
    scope = Reads.user_scope(mount, org_id, user_id, acting.actor.role)

    case Profile.update(mount, scope, user_id, attrs_from_params(params)) do
      {:ok, _user} ->
        {:noreply,
         socket
         |> assign(flash_ok: gettext("Profile saved."))
         |> load(org_id, user_id)}

      {:error, :unavailable} ->
        # The write itself failed (not a refusal): say so, value-free — nothing was saved.
        {:noreply, assign(socket, flash_ok: nil, save_error: gettext("Couldn't save your profile. Nothing was changed — try again."))}

      {:error, _reason} ->
        # An operator-plane plaintext PII write is refused HERE by WriteGuard (the DB
        # unchanged) — surfaced honestly, never silently swallowed.
        {:noreply, assign(socket, flash_ok: nil, save_error: gettext("This change was refused on this plane."))}
    end
  end

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:save_error, fn -> nil end)
      |> assign_new(:flash_ok, fn -> nil end)

    ~H"""
    <div id="settings-profile">
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@samen_mount} org_id={@org_id} user_id={@user_id} active={:profile} />
        </:sidebar>

        <.topbar title={gettext("Profile")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Settings"), gettext("Profile")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
          <% is_nil(@org_id) -> %>
            <.no_org_card mount={@samen_mount} />

          <% @actor_state in [:denied, :unavailable] -> %>
            <.actor_refused state={@actor_state} title={gettext("Profile")} nothing={gettext("there is no profile to show")} />

          <% @load_error != nil -> %>
            <div class="wrap">
              <.error_state class="profile-error" body={@load_error} retry_event="retry_load" />
            </div>

          <% is_nil(@user_id) or is_nil(@user) -> %>
            <div class="wrap">
              <div class="card" id="settings-no-user" style="padding:22px 20px;color:var(--muted)">
                <div style="font-weight:600;color:#2a2b35;margin-bottom:6px">{gettext("No user in context")}</div>
                <p style="margin:0">
                  {gettext("The settings surfaces read the current user from your identity provider (the host wires it); none is set here.")}
                </p>
              </div>
            </div>

          <% true -> %>
            <div class="wrap">
              <div id="settings-profile-panel">
                <div class="gtitle">
                  <h3>{gettext("Your profile")}</h3>
                  <span class="lane">{plane_note(@samen_mount)}</span>
                </div>

                <p :if={@flash_ok} id="settings-profile-ok" style="color:#15803D;margin:8px 0">{@flash_ok}</p>
                <p :if={@save_error} id="settings-profile-error" style="color:#B91C1C;margin:8px 0">{@save_error}</p>

                <.simple_form for={@form} id="settings-profile-form" phx-submit="save">
                  <.form_field field={@form[:handle]} label={gettext("Handle")} />

                  <%= if operator_plane?(@samen_mount) do %>
                    <.form_field field={@form[:full_name]} label={gettext("Full name")} />
                    <.form_field field={@form[:emails]} label={gettext("Email")} />
                  <% else %>
                    <.form_field field={@form[:first]} label={gettext("First name")} />
                    <.form_field field={@form[:last]} label={gettext("Last name")} />
                    <.form_field field={@form[:email]} label={gettext("Email")} type="email" />
                  <% end %>

                  <:actions>
                    <.button type="submit" variant="primary" id="settings-profile-save">{gettext("Save")}</.button>
                  </:actions>
                </.simple_form>
              </div>

              <.language_forms mount={@samen_mount} org_id={@org_id} user={@user} scope={@acting_scope} org_defaults={@org_defaults} notices={assigns[:notices] || %{}} />
            </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- form plumbing -----------------------------------------------------------

  defp blank_form, do: to_form(%{}, as: :profile)

  # Build the form values from the plane-resolved user. On the operator plane the
  # vaulted composites come back as %Masked{} — placed verbatim so form_field/1 renders
  # its read-only •••• branch (no name attr → cannot submit plaintext).
  defp profile_form(user) do
    base = %{"handle" => to_form_value(user.handle)}

    fields =
      case {user.full_name, user.emails} do
        {%Masked{} = name, emails} ->
          %{"full_name" => name, "emails" => masked_or(emails)}

        {name, emails} ->
          # The revealed composite arrives in its JSON-serialized vault form (the E3
          # ship-note posture); decode it to split into editable first/last/email.
          decoded_name = Profile.decode_composite(name)
          decoded_emails = Profile.decode_composite(emails)

          %{
            "first" => to_form_value(Profile.first_of(decoded_name)),
            "last" => to_form_value(Profile.last_of(decoded_name)),
            "email" => to_form_value(primary_email(decoded_emails))
          }
      end

    to_form(Map.merge(base, fields), as: :profile)
  end

  defp masked_or(%Masked{} = m), do: m
  defp masked_or(_), do: %Masked{token: "vt_masked", label: :emails}

  defp attrs_from_params(params) do
    handle = Map.get(params, "handle")

    # The masked (operator) branch submits no first/last/email names, so only :handle
    # rides through — a non-PII edit. The tenant branch carries the composite parts.
    base = if is_binary(handle), do: %{handle: handle}, else: %{}

    base
    |> maybe_full_name(params)
    |> maybe_emails(params)
  end

  defp maybe_full_name(attrs, %{"first" => first, "last" => last}),
    do: Map.put(attrs, :full_name, %{first: blank_nil(first), last: blank_nil(last)})

  defp maybe_full_name(attrs, _), do: attrs

  defp maybe_emails(attrs, %{"email" => email}) when is_binary(email) do
    case blank_nil(email) do
      nil -> attrs
      addr -> Map.put(attrs, :emails, [%{address: addr}])
    end
  end

  defp maybe_emails(attrs, _), do: attrs

  defp blank_nil(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp blank_nil(_), do: nil

  defp to_form_value(nil), do: ""
  defp to_form_value(v) when is_binary(v), do: v
  defp to_form_value(v), do: to_string(v)

  defp primary_email(%Samen.Type.Emails{entries: [%{address: addr} | _]}), do: addr
  defp primary_email(%{entries: [%{address: addr} | _]}), do: addr
  defp primary_email([%{address: addr} | _]), do: addr
  defp primary_email([%{"address" => addr} | _]), do: addr
  defp primary_email(_), do: nil

  defp plane_note(%Mount{plane: %{kind: :operator}}),
    do: gettext("operator plane · vaulted fields masked, plaintext writes refused")

  defp plane_note(_), do: gettext("your account · edit your own profile")
end
