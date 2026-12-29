defmodule Samen.Web.Settings.DeleteAccountLive do
  @moduledoc false
  # The page where a person deletes their own account, `<settings>/security/delete-account`, mounted by `samen_settings_routes` with
  # `spine_sessions: true` in a `live_session` that requires a signed-in person. It names each organization the person belongs to and what
  # happens there (`Samen.Identity.AccountDelete.plan/2`). The write is a plain form to `Samen.Web.Settings.DeleteAccountController`.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Identity.AccountDelete
  alias Samen.Web.Auth.Reauth
  alias Samen.Web.Billing.PlanLive
  alias Samen.Web.Mount

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    mount = socket.assigns.samen_mount
    id = socket.assigns[:samen_credential_id]

    {status, places} =
      cond do
        Samen.Web.Settings.Live.operator_plane?(mount) -> {:operator_plane, []}
        match?({:ok, _}, status = Reauth.status(mount, id)) -> {status, AccountDelete.plan(mods(mount, socket.router), id)}
        true -> {:unavailable, []}
      end

    code = Samen.Web.Outcome.code(socket, :delete_account, nil, params)
    {:ok, assign(socket, status: status, places: places, notice: message(code), refused?: Enum.any?(places, &AccountDelete.refused?(&1.standing)))}
  end

  @doc "The page's path for `mount`."
  @spec path(Mount.t()) :: String.t()
  def path(%Mount{} = mount), do: "#{Mount.label(mount, :settings_path, "/settings")}/security/delete-account"

  @doc false
  # `router`: the app's, which says whether there is a page where an organization ends its subscription.
  def mods(%Mount{} = mount, router \\ nil) do
    names = [org: Org, user: User, membership: Membership, api_key: ApiKey, invitation: Invitation, credential: Credential]
    for {key, name} <- names ++ [session: Session, auth_token: AuthToken, user_identity: UserIdentity], into: %{repo: mount.repo, held_by: &held_by(mount, router, &1, &2)}, do: {key, Mount.resource(mount, name)}
  end

  # Why an organization must not lose its only member `user_id`: it runs the app, or it pays and this person can end that on the plan page. Without such a
  # page the person goes, and the operator's page of the account says that the subscription runs on.
  defp held_by(mount, router, org_id, user_id) do
    cond do
      Samen.Web.Operator.configured_org_id(mount) == org_id -> :operator
      PlanLive.ends_here?(router, mount, org_id, user_id) -> :subscribed
      true -> nil
    end
  end

  @doc "The words for a `status` code of `Samen.Web.Settings.DeleteAccountController`; `nil` for anything else."
  @spec message(term()) :: String.t() | nil
  def message("not_ticked"), do: gettext("Tick the box to say that you want this. Nothing was deleted.")
  def message("wrong_password"), do: gettext("The current password is not right. Nothing was deleted.")
  def message("wrong_code"), do: gettext("That code was not accepted. Each code works once: wait for the next one. Nothing was deleted.")
  def message("no_password"), do: gettext("This account has no password yet. Set one first. Nothing was deleted.")
  def message("last_owner"), do: gettext("An organization would be left without an owner. Nothing was deleted.")
  def message("operator_only"), do: gettext("The organization that runs this app would be left without a member. Nothing was deleted.")
  def message("subscribed"), do: gettext("An organization still pays for a subscription. End it first. Nothing was deleted.")
  def message("changed"), do: gettext("Your organizations changed in the meantime. Nothing was deleted; look at the list and try again.")
  def message("rate_limited"), do: gettext("Too many attempts. Wait a minute and try again.")
  def message("operator_plane"), do: gettext("An account is deleted by its owner, on their own settings page.")
  def message("unavailable"), do: gettext("That could not be done right now. Nothing was deleted; try again.")
  def message(_code), do: nil

  defp consequence(:leaves), do: gettext("You leave. Your profile there is erased.")
  defp consequence(:alone), do: gettext("You are the only member. Your profile is erased; what the organization stored stays until the operator of this app closes it.")
  defp consequence(:last_owner), do: gettext("You are its only owner and others are members. Remove the others on its members page first, or ask whoever runs this app.")
  defp consequence(:operator), do: gettext("It runs this app and you are its only member. Add somebody else first.")
  defp consequence(:subscribed), do: gettext("You are the only member and it still pays for a subscription. End the subscription first.")

  @impl true
  def render(assigns) do
    ~H"""
    <div id="settings-delete-account" class="wrap" style="max-width:560px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("Delete my account")}</h2>
        <p :if={@notice} id="delete-account-notice" role="alert" style="margin:8px 0;color:#B91C1C">{@notice}</p>

        <%= case @status do %>
          <% {:ok, %{asks: asks}} -> %>
            <p style="color:var(--muted)">
              {gettext("You are signed out everywhere and can no longer sign in. Your name and addresses are erased. This cannot be undone.")}
            </p>
            <ul id="delete-account-places">
              <li :for={place <- @places} id={"place-#{place.org_id}"} data-standing={place.standing}>
                <strong>{place.name || gettext("An organization without a name")}</strong>: {consequence(place.standing)}
                <a :if={place.standing == :subscribed} href={"#{PlanLive.path(@socket.router)}?org=#{place.org_id}"} class="place-plan">{gettext("Open the plan page")}</a>
              </li>
            </ul>
            <p :if={asks == :nothing_to_ask} id="delete-account-provider-only">
              {gettext("You sign in through an identity provider and have no password yet. To delete the account here, first set a password: ask for a reset link on the sign-in page.")}
            </p>
            <form :if={asks != :nothing_to_ask and not @refused?} id="delete-account-form" method="post" action={path(@samen_mount)}>
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(path(@samen_mount))} />
              <Samen.Web.Settings.ProofField.proof_field form="account" asks={asks} />
              <div class="field" style="display:flex;align-items:center;gap:8px">
                <input type="checkbox" id="account-sure" name="account[sure]" value="yes" required />
                <label for="account-sure">{gettext("Yes, delete my account")}</label>
              </div>
              <button type="submit" class="btn danger" id="delete-account-submit" style="margin-top:12px">{gettext("Delete my account")}</button>
            </form>
          <% :operator_plane -> %>
            <p id="delete-account-operator-note" style="color:var(--muted)">{message("operator_plane")}</p>
          <% _unreadable -> %>
            <p id="delete-account-unavailable" role="alert">{gettext("Your account could not be read right now. Reload the page to try again.")}</p>
        <% end %>

        <p style="margin-top:16px"><a href={String.replace_suffix(path(@samen_mount), "/delete-account", "")} id="delete-account-back">{gettext("Back to security")}</a></p>
      </div>
    </div>
    """
  end
end
