defmodule Samen.Web.Settings.LanguageController do
  @moduledoc false
  # The POSTs of `Samen.Web.Settings.LanguageForms`: `<settings>/language` (the person's own) and `<settings>/language/organization` (the
  # default of the organisation, an admin's), and the same two under `<settings>/time-zone`. They answer with a new page, in the language and the
  # time zone that were just chosen.
  #
  # The organisation is `Samen.Web.CurrentOrg.resolve/3`'s and the person is the session's, never a posted one. The writes are the governed
  # updates of `User` and `Org`, which refuse a language the app does not offer and a name that is no time zone. The operator plane gets 403: an operator's page is in the
  # operator's language and time zone, whoever's data it shows.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Web.{CurrentOrg, Language, Mount, Outcome, TenantActor}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.{LanguageForms, Profile, Reads}

  def person(conn, params) do
    acting(conn, params, :language, fn mount, scope, user_id, language ->
      with {:ok, user} <- Profile.update(mount, scope, user_id, %{language: language}), do: {:ok, Language.remember(conn, user.language)}
    end)
  end

  def person_time_zone(conn, params) do
    acting(conn, params, :time_zone, fn mount, scope, user_id, time_zone ->
      with {:ok, _user} <- Profile.update(mount, scope, user_id, %{time_zone: time_zone}), do: {:ok, conn}
    end)
  end

  def organization(conn, params), do: of_organization(conn, params, :language)
  def organization_time_zone(conn, params), do: of_organization(conn, params, :time_zone)

  defp of_organization(conn, params, field) do
    acting(conn, params, field, fn mount, acting, _user_id, chosen ->
      scope = TenantActor.write_scope(mount, acting.actor.org_id, acting)

      Guard.write(:settings_org_language, scope, fn ->
        with %{} = org <- LanguageForms.org!(mount, scope, scope.actor.org_id) || {:error, :not_found},
             {:ok, _org} <- org |> Ash.Changeset.for_update(:update, %{field => chosen}, scope: scope) |> Ash.update(scope: scope),
             do: {:ok, conn}
      end)
    end)
  end

  defp acting(%{assigns: %{samen_mount: %Mount{} = mount}} = conn, params, field, write) do
    session = get_session(conn)

    if Samen.Web.Settings.Live.operator_plane?(mount) do
      conn |> put_status(403) |> text(LanguageForms.message(field, "operator_plane"))
    else
      case CurrentOrg.resolve(mount, params, session) do
        nil -> redirect(conn, to: Mount.label(mount, :login_path, "/login"))
        org_id -> mount |> Reads.current_actor(org_id, params, session) |> decide(conn, mount, org_id, params, field, write)
      end
    end
  end

  defp decide({:ok, %{id: id, role: role}}, conn, mount, org_id, params, field, write) do
    posted = params[Atom.to_string(field)]
    chosen = if is_binary(posted) and posted != "", do: posted

    case write.(mount, Reads.user_scope(mount, org_id, id, role), id, chosen) do
      {:ok, conn} -> answer(conn, mount, org_id, field, "saved")
      {:error, :unavailable} -> answer(conn, mount, org_id, field, "unavailable")
      {:error, _reason} -> answer(conn, mount, org_id, field, "refused")
    end
  end

  defp decide({:error, :unavailable}, conn, mount, org_id, _params, field, _write), do: answer(conn, mount, org_id, field, "unavailable")
  defp decide(_nobody, conn, mount, org_id, _params, field, _write), do: answer(conn, mount, org_id, field, "refused")

  defp answer(conn, mount, org_id, field, code) do
    path = Mount.label(mount, :settings_path, "/settings")
    redirect(conn, to: "#{path}?#{URI.encode_query([org: org_id] ++ Outcome.query(conn, field, org_id, code))}")
  end
end
