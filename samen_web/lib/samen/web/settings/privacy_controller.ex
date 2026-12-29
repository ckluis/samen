defmodule Samen.Web.Settings.PrivacyController do
  @moduledoc false
  # The POSTs of the pages under `<settings>/privacy`: `:id/export` answers with the file itself, `:id/erase` asks for an
  # erasure and goes back to the record's page. The host's `:browser` pipeline checks the CSRF token, and
  # `Samen.Web.Settings.Privacy` decides. A refusal by plane or role is 403, an outage is 503.
  #
  # `search` is where the search form goes in a browser without JavaScript: it says so, and the text it carried goes nowhere.
  use Phoenix.Controller, formats: []
  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Web.{CurrentOrg, Mount}
  alias Samen.Web.Settings.{Privacy, Reads}

  def export(conn, params) do
    with_org(conn, params, fn mount, org_id, party ->
      case Privacy.export(mount, org_id, party, params["id"]) do
        {:ok, %{id: id, json: json}} ->
          conn
          |> put_resp_content_type("application/json")
          |> put_resp_header("content-disposition", ~s(attachment; filename="personal-data-#{id}.json"))
          |> put_resp_header("cache-control", "no-store")
          |> send_resp(200, json)

        {:error, reason} ->
          refuse(conn, mount, org_id, params["id"], reason)
      end
    end)
  end

  def erase(conn, params) do
    with_org(conn, params, fn mount, org_id, party ->
      case Privacy.erase(mount, org_id, party, params["id"], params["typed"]) do
        :ok -> back(conn, mount, org_id, params["id"], :asked)
        {:error, reason} -> refuse(conn, mount, org_id, params["id"], reason)
      end
    end)
  end

  def search(conn, params), do: with_org(conn, params, fn mount, org_id, _party -> to_page(conn, mount, org_id, "", :needs_script) end)

  defp with_org(%{assigns: %{samen_mount: %Mount{} = mount}} = conn, params, fun) do
    session = get_session(conn)

    if Samen.Web.Settings.Live.operator_plane?(mount) do
      fun.(mount, nil, %{ref: :none, session_ids: []})
    else
      case CurrentOrg.resolve(mount, params, session) do
        nil -> redirect(conn, to: Mount.label(mount, :login_path, "/login"))
        org_id -> fun.(mount, org_id, Reads.party(mount, params, session))
      end
    end
  end

  defp with_org(conn, _params, _fun), do: conn |> put_status(503) |> text(gettext("no mount"))

  defp refuse(conn, _mount, _org_id, _id, reason) when reason in [:operator_plane, :admin_required],
    do: conn |> put_status(403) |> text(Privacy.message(reason))

  defp refuse(conn, _mount, _org_id, _id, :unavailable), do: conn |> put_status(503) |> text(Privacy.message(:unavailable))
  defp refuse(conn, mount, org_id, _id, :not_found), do: to_page(conn, mount, org_id, "", :not_found)
  defp refuse(conn, mount, org_id, id, reason), do: back(conn, mount, org_id, id, reason)

  # `id` was a record of this organisation, or the decision would have been `:not_found`
  defp back(conn, mount, org_id, id, code), do: to_page(conn, mount, org_id, "/#{URI.encode_www_form(id)}", code)

  defp to_page(conn, mount, org_id, sub_path, code) do
    path = Mount.label(mount, :settings_path, "/settings")
    redirect(conn, to: "#{path}/privacy#{sub_path}?#{URI.encode_query([org: org_id] ++ if(code, do: Samen.Web.Outcome.query(conn, :privacy, org_id, code), else: []))}")
  end
end
