defmodule Samen.Web.Records.RecordsController do
  @moduledoc false
  # The plain-POST fallback of the record screen (ADR-056 D2): `POST /records`, for a browser without JavaScript.
  #
  # It runs the SAME governed create as the LiveView event (`Samen.Web.Records.create/4`). The organisation and the actor come
  # from the server-side gate (`Samen.Web.CurrentOrg`, `Samen.Web.TenantActor`), never from a parameter: a posted `org_id`
  # or `id` is not a form field and is dropped. CSRF is enforced by the host's `:browser` pipeline.
  #
  #   * no signed-in person on an armed host, or no organisation: redirect to the login path;
  #   * no active membership: 403; a lookup that failed: 503 (nothing saved);
  #   * a person below `:member`, or the operator plane: 403;
  #   * saved: redirect to the screen with `status=saved`; refused values: `status=invalid` (a fixed code the page words, signed: `Samen.Web.Outcome`).
  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount
  alias Samen.Web.Records
  alias Samen.Web.TenantActor

  def create(%{assigns: %{samen_mount: %Mount{} = mount}} = conn, params) do
    Samen.Web.SuiteGate.records!(mount)
    session = get_session(conn)
    org_id = CurrentOrg.resolve(mount, params, session)
    path = Mount.label(mount, :records_path, "/records")

    if is_nil(org_id) do
      redirect(conn, to: Mount.label(mount, :login_path, "/login"))
    else
      ref = TenantActor.conn_ref(mount, params, session)
      act(conn, mount, org_id, TenantActor.scope(mount, org_id, ref), params, path)
    end
  end

  def create(conn, _params), do: conn |> put_status(503) |> text(gettext("no mount"))

  defp act(conn, _mount, _org_id, :denied, _params, _path), do: conn |> put_status(403) |> text(gettext("no access"))
  defp act(conn, _mount, _org_id, {:error, :unavailable}, _params, _path), do: conn |> put_status(503) |> text("unavailable")

  defp act(conn, mount, org_id, {:ok, scope}, params, path) do
    if TenantActor.writable?(mount, scope) do
      case Records.create(mount, org_id, scope, Map.get(params, "record", %{})) do
        {:ok, _record} ->
          redirect(conn, to: back(conn, path, org_id, params, "saved"))

        {:error, {:invalid, _messages}} ->
          redirect(conn, to: back(conn, path, org_id, params, "invalid"))

        {:error, :forbidden} ->
          conn |> put_status(403) |> text(gettext("no access"))

        {:error, :unknown_resource} ->
          conn |> put_status(404) |> text(gettext("not found"))

        {:error, _} ->
          conn |> put_status(503) |> text("unavailable")
      end
    else
      conn |> put_status(403) |> text(gettext("no access"))
    end
  end

  # The screen again, keeping an explicit `?org=` selection (the gate re-validates it).
  # The outcome rides as a fixed code (`status`), never a message: the page words it.
  defp back(conn, path, org_id, params, status) do
    org = if is_binary(params["org"]), do: [org: org_id], else: []
    "#{path}?#{URI.encode_query(org ++ Samen.Web.Outcome.query(conn, :records, org_id, status))}"
  end
end
