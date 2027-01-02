defmodule Samen.Web.Ics.ExportController do
  @moduledoc false
  # Framework `.ics` download route (F2; spec §F2/§F8 c8) — the ONLY `.ics`
  # byte-delivery path. Mirrors `Samen.Web.Csv.ExportController` exactly in
  # shape (Mount/session posture, org-scoping, masking rationale):
  #
  #   1. **Org-scope** — the org comes from the session (`Samen.Web.CurrentOrg`),
  #      the scope from the mount's plane. Rows are read org-scoped and keyset-
  #      bounded (`Ics.export/2` → `Reads.page!/3`).
  #
  #   2. **Masking (INV-1)** — there is NO plane gate here and none is needed:
  #      export is safe on EVERY plane because every row is resolved through
  #      `PiiResolution` on the acting plane before serialization. An operator
  #      downloads a `.ics` whose attendee lines are masked — the same pixels
  #      the UI would show.
  #
  #   3. **Audit and limit** — as the CSV export: a delivered file is recorded (actor, org, number of events) BEFORE it is sent, and one
  #      whose line cannot be written is a 503 that delivers nothing; an org above the limit gets 413. Refusals are recorded too.
  #
  # Mount/session posture mirrors `Samen.Web.Csv.ExportController`: mount from
  # `conn.assigns[:samen_mount]`, org via `CurrentOrg.resolve/3`.
  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Web.AccessAudit
  alias Samen.Web.CurrentOrg
  alias Samen.Web.Ics
  alias Samen.Web.Mount
  alias Samen.Web.TenantActor

  def export(conn, params) do
    Samen.Web.SuiteGate.gate!(:calendar)
    mount = conn.assigns[:samen_mount]
    session = get_session(conn)
    org_id = CurrentOrg.conn_org(mount, params, session)

    # WHO exports: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), not `Mount.scope/2`'s fixed
    # `:member`. The export is a read open to every active member; denied -> 403, a failed lookup -> 503, never a default role.
    ref = TenantActor.conn_ref(mount, params, session)
    do_export(conn, mount, org_id, TenantActor.scope(mount, org_id, ref), ref)
  end

  defp do_export(conn, nil, _org_id, _actor, _ref), do: conn |> put_status(503) |> text(gettext("no mount"))
  defp do_export(conn, _mount, nil, _actor, _ref), do: conn |> put_status(404) |> text(gettext("no org"))

  defp do_export(conn, mount, org_id, :denied, ref) do
    AccessAudit.record_refusal(mount, :calendar_export, org_id, %{actor_id: ref_id(ref), outcome: :denied})
    conn |> put_status(403) |> text(gettext("no access"))
  end

  defp do_export(conn, _mount, _org_id, {:error, :unavailable}, _ref), do: conn |> put_status(503) |> text("unavailable")

  defp do_export(conn, mount, org_id, {:ok, scope}, _ref) do
    # The ADR-004 naming convention (see Mount moduledoc): the Calendar
    # scope's blueprint always materializes its one resource at
    # `Module.concat(namespace, Event)` — no separate `:resource` route
    # param needed (unlike CSV, which serves ANY resource of a domain).
    resource = Mount.resource(mount, Event)

    # text: the name of the resource, for the audit record
    line = %{actor_id: scope.actor.id, resource: "Event"}

    case Ics.export_counted(resource, scope, repo: mount.repo) do
      {:ok, ics, events} ->
        # The delivery is gated on its audit line: a copy of the org's data that could not be recorded is not sent.
        case AccessAudit.record(mount, :calendar_export, org_id, Map.merge(line, %{rows: events, outcome: :ok})) do
          :ok ->
            conn
            |> assign(:samen_acting_role, scope.actor.role)
            |> put_resp_content_type("text/calendar")
            |> put_resp_header("content-disposition", ~s(attachment; filename="calendar.ics"))
            |> send_resp(200, ics)

          {:error, :audit_unavailable} ->
            conn |> put_status(503) |> text("unavailable")
        end

      # Fixed, value-free copy: the reason is for the log, never the body.
      {:error, {:too_many_rows, max}} ->
        AccessAudit.record_refusal(mount, :calendar_export, org_id, Map.merge(line, %{outcome: :too_large, limit: max}))
        conn |> put_status(413) |> text(gettext("export too large"))

      {:error, _reason} ->
        AccessAudit.record_refusal(mount, :calendar_export, org_id, Map.put(line, :outcome, :failed))
        conn |> put_status(503) |> text("unavailable")
    end
  end

  defp ref_id({kind, id}) when kind in [:credential, :user, :dev, :operator] and is_binary(id), do: id
  defp ref_id(_), do: nil
end
