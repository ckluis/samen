defmodule Samen.Web.Operator.AccountController do
  @moduledoc """
  The no-JavaScript door of the operator console's "New account": `POST /operator/accounts`, mounted by
  `Samen.Web.Router.samen_operator_routes/2` next to the accounts page. Its form is on that page
  (`Samen.Web.Operator.AccountsLive`), a real `<form method="post">` a browser submits with no script; the page's
  own `save_new` event runs the same `Samen.Web.Operator.Accounts` write.

  ## The same authority as the console

  The operator role is derived from the AUTHENTICATED session (`Samen.Web.Operator.Authz.resolve_role/2`: the host's
  `:operator_authority` seam, fail closed), never from the mount or a param:

    * a visitor who is not an operator (anonymous, a tenant owner, a member of the operator organisation below the
      console roles) is sent to the sign-in path and nothing is written;
    * an operator without a write role (`:operator_readonly`) is sent back to the list with a refusal and nothing is
      written;
    * the router's browser pipeline carries the CSRF check: a POST without the page's token never reaches this action.

  The write is `Samen.Web.Operator.Accounts.open/4`. Every outcome is a redirect to the list with a flash: no mail
  link, token or address is put in the response.
  """
  use Phoenix.Controller, formats: [:html]

  alias Samen.Web.Mount
  alias Samen.Web.Operator.Accounts
  alias Samen.Web.Operator.Authz

  @roles Samen.OperatorPlane.Actor.roles()

  @doc "`POST /operator/accounts` with `form[name]`, `form[plan]`, `form[slug]`, `form[owner_email]`."
  def create(conn, params) do
    conn = conn |> fetch_session() |> fetch_flash()
    mount = conn.private.samen_mount
    session = get_session(conn)
    role = Authz.resolve_role(mount, session)

    if role in @roles do
      result = Accounts.open(mount, role, Accounts.operator_id(mount, session), form_params(params))
      conn |> put_outcome(result) |> redirect(to: list_path(mount))
    else
      redirect(conn, to: Mount.label(mount, :login_path, "/login"))
    end
  end

  defp form_params(%{"form" => %{} = form}), do: form
  defp form_params(_params), do: %{}

  defp put_outcome(conn, {:ok, org, invite}) do
    message = ["Account #{org.name} created.", Accounts.invite_notice(invite)] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
    put_flash(conn, if(match?({:not_sent, _}, invite), do: :error, else: :info), message)
  end

  defp put_outcome(conn, {:error, :forbidden}), do: put_flash(conn, :error, "You don't have permission to open accounts.")

  defp put_outcome(conn, {:error, :invalid_plan}),
    do: put_flash(conn, :error, "That plan is not offered. Pick one of the configured plans, or leave it blank.")

  defp put_outcome(conn, {:error, :no_mail}),
    do: put_flash(conn, :error, "No mail is sent here, so the owner cannot be invited. Nothing was written.")

  defp put_outcome(conn, {:error, :invalid}), do: put_flash(conn, :error, "That account could not be saved: check the name and the slug.")
  defp put_outcome(conn, {:error, _}), do: put_flash(conn, :error, Samen.Web.Reads.Guard.write_copy(:unavailable, "save that account"))

  defp list_path(mount), do: Mount.label(mount, :operator_path, "/operator") <> "/accounts"
end
