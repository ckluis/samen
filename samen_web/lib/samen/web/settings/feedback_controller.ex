defmodule Samen.Web.Settings.FeedbackController do
  @moduledoc false
  # `POST <settings>/feedback`: the one write of `Samen.Web.Settings.FeedbackLive`, with and without JavaScript. The organization is
  # `Samen.Web.CurrentOrg.resolve/3`'s and the person the session's, never the form's.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Web.{CurrentOrg, Feedback, Mount, Outcome}
  alias Samen.Web.Settings.Reads

  def create(%{assigns: %{samen_mount: %Mount{} = mount}} = conn, params) do
    session = get_session(conn)

    if Samen.Web.Settings.Live.operator_plane?(mount) do
      conn |> put_status(403) |> text(elem(Feedback.message("forbidden"), 1))
    else
      case CurrentOrg.resolve(mount, params, session) do
        nil ->
          redirect(conn, to: Mount.label(mount, :login_path, "/login"))

        org_id ->
          {_done, code} = Feedback.write(mount, org_id, Reads.party(mount, params, session), if(is_map(params["feedback"]), do: params["feedback"], else: %{}))
          redirect(conn, to: "#{Feedback.path(mount)}?#{URI.encode_query([org: org_id] ++ Outcome.query(conn, :feedback, org_id, code))}")
      end
    end
  end
end
