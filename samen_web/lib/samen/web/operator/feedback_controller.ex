defmodule Samen.Web.Operator.FeedbackController do
  @moduledoc false
  # `POST /operator/feedback/:id`: sets the status of a feedback, and `/ask` asks its organization to show the text, for
  # `Samen.Web.Operator.FeedbackLive`. The operator's role and person come from the
  # session (`Samen.Web.Operator.Authz`), never from the form. Somebody who is no operator goes to the sign-in page.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Web.{Feedback, Mount, Outcome}
  alias Samen.Web.Operator.{Accounts, Authz}

  @roles Samen.OperatorPlane.Actor.roles()

  def status(conn, %{"id" => id} = params),
    do: with_operator(conn, params, fn mount, role, operator_id -> mount |> Feedback.set_status(role, operator_id, id, params["status"]) |> elem(1) end)

  def ask(conn, %{"id" => id} = params),
    do: with_operator(conn, params, fn mount, role, operator_id -> "ask_#{Feedback.ask(mount, role, operator_id, id, params["reason"])}" end)

  defp with_operator(conn, params, fun) do
    conn = fetch_session(conn)
    mount = conn.private.samen_mount
    session = get_session(conn)
    role = Authz.resolve_role(mount, session)

    if role in @roles do
      code = fun.(mount, role, Accounts.operator_id(mount, session))
      show = if params["show"] in ["seen", "done", "all"], do: params["show"], else: "new"
      redirect(conn, to: "#{Feedback.operator_path(mount)}?#{URI.encode_query([show: show] ++ Outcome.query(conn, :operator_feedback, nil, code))}")
    else
      redirect(conn, to: Mount.label(mount, :login_path, "/login"))
    end
  end
end
