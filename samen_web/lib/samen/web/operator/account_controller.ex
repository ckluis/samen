defmodule Samen.Web.Operator.AccountController do
  @moduledoc false
  # The no-JavaScript door of the operator console's account writes, mounted by `Samen.Web.Router.samen_operator_routes/2`:
  #
  #   * `POST /operator/accounts` — "Open an account" (the form on the accounts page, `Samen.Web.Operator.AccountsLive`);
  #   * `POST /operator/accounts/:id/owner` — "Invite an owner" (the form on the account's page,
  #     `Samen.Web.Operator.AccountDetailLive`).
  #
  # Each is a real `<form method="post">` a browser submits with no script; the pages' own events (`save_new`,
  # `invite_owner`) run the same `Samen.Web.Operator.Accounts` functions with the same arguments, and both doors show the
  # message `Samen.Web.Operator.Accounts.message/1` words.
  #
  # ## The same authority as the console
  #
  # The operator role is derived from the AUTHENTICATED session (`Samen.Web.Operator.Authz.resolve_role/2`: the host's
  # `:operator_authority` seam, fail closed), never from the mount or a param:
  #
  #   * a visitor who is not an operator (anonymous, a tenant owner, a member of the operator organisation below the
  #     console roles) is sent to the sign-in path and nothing is written;
  #   * an operator without a write role (`:operator_readonly`) is refused with a message and nothing is written;
  #   * the router's browser pipeline checks the CSRF token: a POST without the page's token never reaches an action.
  #
  # Every outcome is a redirect to the list (or the account's page) with a flash: no mail link, token or address is put in
  # the response.
  use Phoenix.Controller, formats: [:html]

  alias Samen.Web.Mount
  alias Samen.Web.Operator.Accounts
  alias Samen.Web.Operator.Authz

  @roles Samen.OperatorPlane.Actor.roles()

  @doc "`POST /operator/accounts` with `form[name]`, `form[plan]`, `form[slug]`, `form[owner_email]`."
  def create(conn, params) do
    with_operator(conn, fn conn, mount, role, operator_id ->
      result = Accounts.open(mount, role, operator_id, form_params(params))
      conn |> flash(Accounts.message(result)) |> redirect(to: base_path(mount))
    end)
  end

  @doc "`POST /operator/accounts/:id/owner` with `form[owner_email]`."
  def invite_owner(conn, %{"id" => id} = params) do
    with_operator(conn, fn conn, mount, role, operator_id ->
      owner = params |> form_params() |> Map.get("owner_email")
      result = Accounts.invite_owner_to(mount, role, operator_id, id, owner)
      conn |> flash(Accounts.message(result)) |> redirect(to: base_path(mount) <> "/" <> to_string(id))
    end)
  end

  defp with_operator(conn, fun) do
    conn = conn |> fetch_session() |> fetch_flash()
    mount = conn.private.samen_mount
    session = get_session(conn)
    role = Authz.resolve_role(mount, session)

    if role in @roles,
      do: fun.(conn, mount, role, Accounts.operator_id(mount, session)),
      else: redirect(conn, to: Mount.label(mount, :login_path, "/login"))
  end

  defp form_params(%{"form" => %{} = form}), do: form
  defp form_params(_params), do: %{}

  defp flash(conn, {kind, text}), do: put_flash(conn, kind, text)

  defp base_path(mount), do: Mount.label(mount, :operator_path, "/operator") <> "/accounts"
end
