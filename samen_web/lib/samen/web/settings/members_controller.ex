defmodule Samen.Web.Settings.MembersController do
  @moduledoc false
  # The two POSTs of the members page (`samen_settings_routes`): `<path>/members/:id/role` and `<path>/members/:id/remove`.
  # They are the page's only writes, with and without JavaScript; the host's `:browser` pipeline checks the CSRF token.
  #
  # The organisation is `Samen.Web.CurrentOrg.resolve/3`'s, the person is the session's
  # (`Samen.Web.Settings.Reads.party/3`), and `Samen.Web.Settings.Members.decide/6` decides. A refusal by plane or role is
  # 403, an outage is 503, and everything else goes back to the page with a fixed `status` code that the page words.
  use Phoenix.Controller, formats: []
  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Web.Auth.SessionSockets
  alias Samen.Web.{CurrentOrg, Mount}
  alias Samen.Web.Settings.{Members, Reads}

  def role(conn, params), do: decide(conn, params, {:change_role, params["role"]})
  def remove(conn, params), do: decide(conn, params, :remove)

  defp decide(%{assigns: %{samen_mount: %Mount{} = mount}} = conn, params, decision) do
    session = get_session(conn)
    operator? = Samen.Web.Settings.Live.operator_plane?(mount)

    case if(operator?, do: :operator, else: CurrentOrg.resolve(mount, params, session)) do
      nil ->
        redirect(conn, to: Mount.label(mount, :login_path, "/login"))

      :operator ->
        answer(conn, mount, nil, Members.decide(mount, nil, %{ref: :none, session_ids: []}, decision, params))

      org_id ->
        opts = [on_sessions_revoked: &SessionSockets.disconnect(conn, &1)]
        answer(conn, mount, org_id, Members.decide(mount, org_id, Reads.party(mount, params, session), decision, params, opts))
    end
  end

  defp decide(conn, _params, _decision), do: conn |> put_status(503) |> text(gettext("no mount"))

  defp answer(conn, _mount, _org_id, {:error, reason}) when reason in [:operator_plane, :admin_required],
    do: conn |> put_status(403) |> text(Members.message(reason))

  defp answer(conn, _mount, _org_id, {:error, :unavailable}),
    do: conn |> put_status(503) |> text(Members.message(:unavailable))

  defp answer(conn, mount, org_id, {_ok_or_error, code}) do
    path = Mount.label(mount, :settings_path, "/settings")
    redirect(conn, to: "#{path}/members?#{URI.encode_query([org: org_id] ++ Samen.Web.Outcome.query(conn, :members, org_id, code))}")
  end
end
