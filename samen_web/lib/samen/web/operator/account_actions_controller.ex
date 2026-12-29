defmodule Samen.Web.Operator.AccountActionsController do
  @moduledoc false
  # `POST /operator/accounts/:id/actions/:what`: the one write of `Samen.Web.Operator.AccountActionsLive`, with and without JavaScript. The operator role
  # and person come from the session (`Samen.Web.Operator.Authz`), never from the form. Somebody who is no operator goes to the sign-in page.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Web.{Mount, Outcome}
  alias Samen.Web.Operator.{AccountActions, Accounts, Authz}

  @roles Samen.OperatorPlane.Actor.roles()

  def run(conn, %{"id" => id, "what" => what} = params) do
    conn = fetch_session(conn)
    mount = conn.private.samen_mount
    session = get_session(conn)
    role = Authz.resolve_role(mount, session)

    if role in @roles do
      form = if is_map(params["action"]), do: params["action"], else: %{}
      {_done, code} = AccountActions.run(mount, role, Accounts.operator_id(mount, session), id, what, form)
      redirect(conn, to: "#{AccountActions.path(mount, URI.encode_www_form(id))}?#{URI.encode_query(Outcome.query(conn, :account_actions, id, code))}")
    else
      redirect(conn, to: Mount.label(mount, :login_path, "/login"))
    end
  end
end
