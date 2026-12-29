defmodule Samen.Web.Auth.InviteAcceptLive do
  @moduledoc false
  # A5 — team invitation accept (ADR-035 §5 A5). Mounted at `GET
  # /invite/:token` by `Samen.Web.Router.samen_auth_routes/1`. **Pre-actor
  # public** (ADR-035 §6): the page shows only what the token holder needs.
  #
  # On mount, `Samen.Identity.Invite.preview/2` (non-mutating) checks the raw
  # `:token` path param and says which of three cases the token is in. A GET never joins anyone: a
  # mail scanner that fetches the link changes nothing.
  #
  #   * an address whose account is confirmed: the page names the organisation and shows a Join button, a POST to
  #     `Samen.Web.Auth.AccountController.accept_invite/2` with no password;
  #   * an address with no account: a password form (token possession is the email-ownership proof, the account is made
  #     confirmed);
  #   * an address whose account was never confirmed: the same form, asking for a NEW password (the accept proves the
  #     address through the reset path and replaces the password).
  #
  # `{:error, :expired | :revoked | :already_accepted | :invalid_token}` all
  # render distinct, honest copy — unlike sign-in/reset, an invite link is not
  # an account-existence oracle surface (the recipient already knows they were
  # invited; distinguishing "expired" from "revoked" is a real UX kindness,
  # not a leak).
  #
  # ## No-JS HTTP fallback (T110)
  #
  # The invite `:token` is legitimately PART of the URL path, but a joining
  # member's PASSWORD must never be. The needs-registration password form carries
  # a REAL `action="/invite/:token"` + `method="post"` so a no-JS browser POSTs
  # the password in the BODY to `Samen.Web.Auth.AccountController.accept_invite/2`
  # (the authoritative `Invite.accept/3` site). On the JS path, `phx-submit` does
  # a cheap inline password-length check for UX, then arms `phx-trigger-action`
  # to fire that SAME POST. Status returns as `?joined=1` / `?error=weak_password` / `?error=<terminal>`,
  # honored by `mount/3` BEFORE re-running `preview/2` (which, post-accept, would
  # otherwise report `already_accepted`).
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  alias Samen.Auth.PasswordPolicy
  alias Samen.Identity.Invite
  alias Samen.Web.Mount

  @impl true
  def mount(%{"token" => token} = params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    mount = socket.assigns.samen_mount

    socket =
      assign(socket,
        token: token,
        form: blank_form(),
        error: nil,
        joined?: false,
        needs_registration?: false,
        invite_case: :new,
        join_org: nil,
        trigger_submit: false
      )

    # T110 — the controller redirects back here with a NON-secret status flag
    # after a no-JS POST accept. Honor it BEFORE `preview/2`: a just-consumed
    # token would otherwise preview as `already_accepted` and mask the success.
    cond do
      params["joined"] == "1" ->
        {:ok, assign(socket, joined?: true)}

      params["error"] == "weak_password" ->
        {:ok,
         assign(socket,
           needs_registration?: true,
           invite_case: registration_case(mods(mount), token),
           error: gettext("Password must be at least %{min_length} characters.", min_length: PasswordPolicy.min_length())
         )}

      is_binary(params["error"]) ->
        {:ok, assign(socket, error: error_code_message(params["error"]))}

      true ->
        preview_mount(socket, mount, token)
    end
  end

  defp preview_mount(socket, mount, token) do
    case Invite.preview(mods(mount), token) do
      {:ok, %{needs_registration?: false, invitation: invitation}} ->
        # An account whose address is confirmed joins on the Join button (a POST), never on the GET of the link: a
        # mail scanner that fetches the link changes nothing. The page names the organisation the token is for.
        {:ok, assign(socket, join_org: org_name(mount, invitation.org_id))}

      {:ok, %{needs_registration?: true, case: kind}} ->
        # preview/2 is NON-mutating: the password form and the terminal-error render below read the same row on the
        # dead render and on the connected re-mount, so the page is the same both times. Nothing joins on a GET.
        {:ok, assign(socket, needs_registration?: true, invite_case: kind)}

      {:error, reason} ->
        {:ok, assign(socket, error: preview_error(reason))}
    end
  end

  @impl true
  def handle_event("accept", %{"accept" => %{"password" => password}} = params, socket) do
    # JS-connected path: inline password-length check for UX, then arm the real
    # POST. The authoritative `Invite.accept/3` runs in
    # `Samen.Web.Auth.AccountController.accept_invite/2`, which a no-JS submit hits.
    case PasswordPolicy.validate(password) do
      :ok ->
        {:noreply, assign(socket, form: to_form(params["accept"], as: :accept), error: nil, trigger_submit: true)}

      {:error, _weak} ->
        {:noreply,
         assign(socket,
           needs_registration?: true,
           error: gettext("Password must be at least %{min_length} characters.", min_length: PasswordPolicy.min_length()),
           trigger_submit: false
         )}
    end
  end

  defp preview_error(:suspended_member),
    do: gettext("Your membership of this organisation is suspended. An administrator reactivates it; an invitation does not.")

  defp preview_error(:address_taken),
    do: gettext("An account for this address was made while you were on this page. Open the invitation link again to join; your password was not changed.")

  defp preview_error(:expired), do: gettext("This invitation has expired.")
  defp preview_error(:revoked), do: gettext("This invitation was revoked.")
  defp preview_error(:already_accepted), do: gettext("This invitation has already been accepted.")
  defp preview_error(_), do: gettext("This invite link is invalid.")

  # The `?error=<code>` flags `AccountController.accept_invite/2` redirects with.
  defp error_code_message("suspended"), do: preview_error(:suspended_member)
  defp error_code_message("account_exists"), do: preview_error(:address_taken)
  defp error_code_message("expired"), do: preview_error(:expired)
  defp error_code_message("revoked"), do: preview_error(:revoked)
  defp error_code_message("already_accepted"), do: preview_error(:already_accepted)
  defp error_code_message(_), do: preview_error(:invalid_token)

  # The case the token is in, for a page that is re-shown after a refused password (`:new` when it cannot be told).
  defp registration_case(mods, token) do
    case Invite.preview(mods, token) do
      {:ok, %{case: kind}} -> kind
      _ -> :new
    end
  end

  # The name of the organisation the token is for (a plain name, not PII): what the person is asked to join.
  defp org_name(mount, org_id) do
    require Ash.Query

    Mount.resource(mount, Org)
    |> Ash.Query.filter(id == ^org_id)
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.limit(1)
    # authz-scope: pre-actor page keyed on the organisation id of the token's own invitation row (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [%{name: name}] when is_binary(name) and name != "" -> name
      _ -> gettext("this organisation")
    end
  end

  defp invite_action(%Mount{} = mount, token), do: "#{Mount.label(mount, :invite_path, "/invite")}/#{token}"

  defp mods(%Mount{} = mount) do
    %{
      invitation: Mount.resource(mount, Invitation),
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      membership: Mount.resource(mount, Membership),
      auth_token: Mount.resource(mount, AuthToken),
      user_identity: Mount.resource(mount, UserIdentity),
      session: Mount.resource(mount, Session),
      repo: mount.repo
    }
  end

  defp blank_form, do: to_form(%{}, as: :accept)

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="auth-invite-accept" class="wrap" style="max-width:420px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <div :if={@joined?}>
          <h2 id="invite-accept-ok" style="margin:0 0 4px">{gettext("You're in")}</h2>
          <p style="margin:0;color:var(--muted)">
            {gettext("The invitation was accepted — you can sign in now.")}
          </p>
        </div>

        <div :if={not @joined? and @needs_registration?}>
          <h2 :if={@invite_case != :unconfirmed} style="margin:0 0 4px">{gettext("Set a password to join")}</h2>
          <h2 :if={@invite_case == :unconfirmed} id="invite-accept-unconfirmed" style="margin:0 0 4px">{gettext("Set a new password to join")}</h2>
          <p :if={@invite_case == :unconfirmed} style="margin:0 0 8px;color:var(--muted)">
            {gettext("An account for this address exists whose address was never confirmed. This invitation confirms it, replaces its password with the one you set here and signs out everything it had.")}
          </p>
          <p :if={@error} id="invite-accept-form-error" style="color:#B91C1C;margin:8px 0">{@error}</p>
          <.simple_form
            for={@form}
            id="invite-accept-form"
            action={invite_action(@samen_mount, @token)}
            method="post"
            phx-submit="accept"
            phx-trigger-action={@trigger_submit}
          >
            <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />

            <.form_field field={@form[:password]} label={gettext("Password")} type="password" required />
            <:actions>
              <.button type="submit" variant="primary" id="invite-accept-submit">{gettext("Join")}</.button>
            </:actions>
          </.simple_form>
        </div>

        <div :if={not @joined? and not @needs_registration? and is_nil(@error) and @join_org}>
          <h2 id="invite-join-title" style="margin:0 0 4px">{gettext("Join %{join_org}", join_org: @join_org)}</h2>
          <p style="margin:0 0 12px;color:var(--muted)">{gettext("You have an account for this address. Joining adds you to this organisation; your password and your other organisations stay as they are.")}</p>
          <form id="invite-join-form" action={invite_action(@samen_mount, @token)} method="post">
            <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
            <.button type="submit" variant="primary" id="invite-join-submit">{gettext("Join")}</.button>
          </form>
        </div>

        <div :if={not @joined? and not @needs_registration? and @error}>
          <h2 id="invite-accept-error-title" style="margin:0 0 4px">{gettext("Couldn't accept this invite")}</h2>
          <p id="invite-accept-error" style="margin:0;color:#B91C1C">{@error}</p>
        </div>
      </div>
    </div>
    """
  end
end
