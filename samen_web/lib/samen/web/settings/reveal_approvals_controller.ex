defmodule Samen.Web.Settings.RevealApprovalsController do
  @moduledoc false
  # The plain-POST form of a reveal decision (ADR-056 D4), for a browser without JavaScript:
  # `POST <settings>/reveal-approvals/:request_id/approve` and `.../deny`, mounted by
  # `Samen.Web.Router.samen_settings_routes/3`.
  #
  # It runs the SAME decision as the page event (`Samen.Web.Settings.RevealDecision.decide/5`). The organisation and the person
  # come from the server-side gate and the session (`Samen.Web.CurrentOrg`, `Samen.Web.Settings.Reads.party/3`); the request
  # carries only which request and an organisation selection the gate validates. CSRF is enforced by the host's `:browser`
  # pipeline.
  #
  #   * nobody signed in on an armed host, or no organisation: redirect to the login path;
  #   * the operator plane, or a person below admin: 403; a lookup that failed: 503 (nothing decided);
  #   * every other outcome: redirect to the page with a fixed, signed `status` code the page words
  #     (`Samen.Web.Settings.RevealDecision.message/1`). The answer never carries a value.
  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount
  alias Samen.Web.Settings.Reads
  alias Samen.Web.Settings.RevealDecision

  def approve(conn, params), do: decide(conn, params, :approve)
  def deny(conn, params), do: decide(conn, params, :deny)

  defp decide(%{assigns: %{samen_mount: %Mount{plane: %{kind: :operator}} = mount}} = conn, params, action),
    do: answer(conn, mount, nil, action, RevealDecision.decide(mount, nil, %{ref: :none, session_ids: []}, params["request_id"], action))

  defp decide(%{assigns: %{samen_mount: %Mount{} = mount}} = conn, params, action) do
    session = get_session(conn)

    case CurrentOrg.resolve(mount, params, session) do
      nil ->
        redirect(conn, to: Mount.label(mount, :login_path, "/login"))

      org_id ->
        party = Reads.party(mount, params, session)
        answer(conn, mount, org_id, action, RevealDecision.decide(mount, org_id, party, params["request_id"], action))
    end
  end

  defp decide(conn, _params, _action), do: conn |> put_status(503) |> text(gettext("no mount"))

  defp answer(conn, _mount, _org_id, _action, {:error, reason}) when reason in [:operator_plane, :admin_required],
    do: conn |> put_status(403) |> text(RevealDecision.message(reason))

  defp answer(conn, _mount, _org_id, _action, {:error, :unavailable}),
    do: conn |> put_status(503) |> text(RevealDecision.message(:unavailable))

  defp answer(conn, mount, org_id, _action, {:error, reason}), do: back(conn, mount, org_id, reason)
  defp answer(conn, mount, org_id, :approve, {:ok, _grant}), do: back(conn, mount, org_id, :approved)
  defp answer(conn, mount, org_id, :deny, {:ok, _request}), do: back(conn, mount, org_id, :denied)

  defp back(conn, mount, org_id, code) do
    path = Mount.label(mount, :settings_path, "/settings")
    redirect(conn, to: "#{path}/reveal-approvals?#{URI.encode_query([org: org_id] ++ Samen.Web.Outcome.query(conn, :reveal_approvals, org_id, code))}")
  end
end
