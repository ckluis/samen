defmodule Samen.Web.Operator.RecordsController do
  @moduledoc false
  # The plain-POST forms of the operator's record screen (`Samen.Web.Operator.RecordsLive`, ADR-056 D4), for a browser without
  # JavaScript, mounted by `Samen.Web.Router.samen_operator_routes/2` where the console names its record type (`records:`):
  #
  #   * `POST <operator>/impersonation/:org_id` with `reason`: open an audited impersonation session
  #     (`Samen.Web.Operator.Impersonation.open_for_records/5`);
  #   * `POST <operator>/records/:org_id/reveal` with `record_id` and `reason`: ask for one record's protected fields
  #     (`Samen.Web.Operator.RecordReveal.request/4`).
  #
  # Each runs the SAME function as the page's event. The operator and the role come from the AUTHENTICATED session
  # (`Samen.Web.Operator.Authz.resolve_role/2`, fail closed, in every environment), never from the request; somebody who is no
  # operator is sent to the sign-in path. CSRF is enforced by the host's `:browser` pipeline.
  #
  # Every other outcome is a redirect to the record screen of that account with a flash. The target is built here, not taken
  # from the request, and the answer never carries a value, a record or the reason.
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn

  alias Samen.Web.{Mount, Operator}
  alias Samen.Web.Operator.{Authz, Impersonation, RecordReveal}

  @roles Samen.OperatorPlane.Actor.roles()

  def open_session(conn, %{"org_id" => org_id} = params) do
    with_operator(conn, fn conn, mount, role, operator_id ->
      outcome =
        case Impersonation.open_for_records(operator_id, role, org_id, params["reason"], Operator.otp_app(mount)) do
          {:ok, _session} -> :opened
          {:error, reason} -> reason
        end

      back(conn, mount, org_id, Impersonation.open_message(outcome))
    end)
  end

  def request_reveal(conn, %{"org_id" => org_id} = params) do
    with_operator(conn, fn conn, mount, role, operator_id ->
      asks = %{mount: mount, operator_id: operator_id, operator_role: role}

      outcome =
        case RecordReveal.request(asks, org_id, params["record_id"], params["reason"]) do
          {:ok, _request} -> :requested
          {:error, reason} -> reason
        end

      back(conn, mount, org_id, RecordReveal.message(outcome))
    end)
  end

  defp with_operator(conn, fun) do
    conn = conn |> fetch_session() |> fetch_flash()
    mount = conn.private.samen_mount
    session = get_session(conn)
    role = Authz.resolve_role(mount, session)

    if role in @roles,
      do: fun.(conn, mount, role, Impersonation.request_operator_id(mount, session)),
      else: redirect(conn, to: Mount.label(mount, :login_path, "/login"))
  end

  defp back(conn, mount, org_id, {kind, text}),
    do: conn |> put_flash(kind, text) |> redirect(to: records_path(mount, org_id))

  @doc "The record screen of the account `org_id` on this console."
  @spec records_path(Mount.t(), term()) :: String.t()
  def records_path(mount, org_id), do: "#{base(mount)}/records/#{segment(org_id)}"

  @doc "Where the screen's open-session form posts."
  @spec session_path(Mount.t(), term()) :: String.t()
  def session_path(mount, org_id), do: "#{base(mount)}/impersonation/#{segment(org_id)}"

  @doc "Where a row's request form posts."
  @spec reveal_path(Mount.t(), term()) :: String.t()
  def reveal_path(mount, org_id), do: records_path(mount, org_id) <> "/reveal"

  defp base(mount), do: Mount.label(mount, :operator_path, "/operator")

  # one path segment, whatever the request put there
  defp segment(org_id), do: org_id |> to_string() |> URI.encode(&URI.char_unreserved?/1)
end
