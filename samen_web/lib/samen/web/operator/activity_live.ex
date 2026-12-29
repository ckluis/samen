defmodule Samen.Web.Operator.ActivityLive do
  @moduledoc false
  # Framework OPERATOR / per-tenant activity feed at `/operator/activity/:org_id`
  # (R3/T115; `_orch/ux/dogfood-report.md` R4 — P4's "what changed in org X in
  # the last 24h?" job-test FAIL, `_orch/ux/persona-4-operator-daily.md` F7).
  # Answers it with a chronological, org-scoped, time-windowed reader over
  # `Samen.Web.Operator.ActivityReads.activity/3` — the governance tier
  # (`aud_event`: T38's mandatory impersonation-write rows (P7-F1) + the org's
  # OTHER governance events — webhook/file/notification/ticket-breach/
  # workflow/marketing "system" events + the Approval decision lifecycle, each
  # independently org-scoped per the reads module's INV-2 discipline) merged
  # with the business-history tier (T119's `versioned` Version-row diffs, when a
  # host has adopted them). Reached from the account drill-down's "Activity →"
  # link, mirroring `DeliverabilityLive`/`AutomationHealthLive`'s org_id-keyed,
  # no-separate-index shape.
  #
  # ## Coverage caveat is RENDERED, not just documented (T115 fix round 3)
  #
  # Four `aud_event` families carry no org-linkable field and are excluded from
  # `ActivityReads`'s queries (see its moduledoc): `operator_suspension`,
  # `break_glass`, `grant_lifecycle`/`erasure`, `record_archived`/
  # `record_restored`. That exclusion is disclosed ON THE PAGE ITSELF (the
  # `#coverage-caveat` block below the token-blind bar) — an operator reading
  # this screen must be able to see the feed is NOT a complete org governance
  # change-log without reading source or a status doc.
  #
  # ## Read-only feed (done-criterion 4) + the T150 open-session affordance
  #
  # The feed itself is a pure reader — the only feed navigation is plain `<a href>`
  # window-selector links (24h / 7d / 30d), which work identically with or without the
  # LiveView client wired (ADR-042 Class B). The ONE `phx-submit` on this page is the
  # T150 open-session affordance rendered EXCLUSIVELY on the deny state (no active
  # impersonation session): a per-tenant activity drill-in requires a real, reason-
  # required `Samen.Impersonation` session so the access lands in the tenant's ledger.
  # Once a session is open the feed renders and no form is shown.
  #
  # ## Masking (INV-1)
  #
  # Governance-tier rows are token-blind BY CONSTRUCTION: no attribute value is
  # ever written to `aud_event`'s `event_type`/`subject_id`/`actor_id`/
  # `correlation_id` (`Samen.Audit.ImpersonationEmit` writes only object-refs/ids,
  # never a subject value). The one free-text field, `detail`, is rendered
  # VERBATIM — it is PII-reason-scanned at WRITE time (`Samen.PiiReasonScan`,
  # `Samen.AuditChain.Writer.write/2`, fail-closed REJECT on a bare PII-shaped
  # string) BEFORE it ever reaches this table, so this page never needs to (and
  # never does) touch it further. Business-history-tier rows can carry a
  # vault-routed diff value; `ActivityReads.mask_changes/2` renders it as its
  # token/class marker via `Samen.Type.VaultField.cast_stored/2` — a STATIC cast
  # with no grant argument, so this page is structurally incapable of resolving a
  # diff to plaintext. It never calls `Samen.Api.PiiResolution`, never unwraps a
  # `%Masked{}` — see the reads module moduledoc.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Operator.Live

  alias Samen.Web.LoadOnce
  alias Samen.Web.Operator.ActivityReads
  alias Samen.Web.Operator.Impersonation

  @impl true
  def mount(params, session, socket) do
    socket =
      socket
      |> assign_mount(session)
      |> Impersonation.assign_identity(session, params)

    {org_id, hours} = {Map.get(params, "org_id"), window_hours_param(params)}
    {:ok, LoadOnce.mounted(socket, session, {org_id, hours}, &load(&1, org_id, hours))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = Map.get(params, "org_id") || socket.assigns[:org_id]
    hours = window_hours_param(params)
    {:noreply, LoadOnce.params(socket, {org_id, hours}, &load(&1, org_id, hours))}
  end

  @impl true
  # The error state's "Try again": re-run the (session-gated) feed read.
  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns[:org_id], socket.assigns[:window_hours_param])}

  def handle_event("open_session", %{"reason" => reason}, socket) do
    org_id = socket.assigns[:org_id]

    case Impersonation.open_from_socket(socket, org_id, reason) do
      {:ok, _session} -> {:noreply, load(socket, org_id, socket.assigns[:window_hours_param])}
      {:error, reason} -> {:noreply, assign(socket, open_error: open_error_copy(reason))}
    end
  end

  defp open_error_copy(:reason_required), do: gettext("A reason for access is required.")
  defp open_error_copy(:not_authorized), do: gettext("Your operator role may not open an impersonation session.")
  defp open_error_copy({:pii_shaped_reason, _}), do: gettext("The reason must name the ticket, not the person.")
  defp open_error_copy(_), do: gettext("The impersonation session could not be opened.")

  defp window_hours_param(params), do: Map.get(params, "window_hours")

  @doc false
  # `opts` carries the sanctioned `:now` clock-injection seam (mirrors
  # `AccountDetailLive.load/3`) plus a `:feed` override — production
  # mount/handle_params pass neither, so the REAL `ActivityReads.activity/3`
  # read decides. `:feed` exists solely for the masking sabotage-twin test
  # (render a manufactured feed item to prove the DOM-scan below is refutable
  # without standing up a live `versioned` DB fixture — see
  # `activity_masking_test.exs`).
  def load(socket, org_id, window_hours, opts \\ []) do
    mount = socket.assigns[:samen_mount]

    case Keyword.fetch(opts, :feed) do
      {:ok, override} ->
        # `:feed` injection seam (masking sabotage-twin) — bypasses the session gate; it is
        # exercising the DOM-scan refutability, not the T150 gate.
        assign(socket, org_id: org_id, window_hours_param: window_hours, feed: override, impersonation: :active, open_error: nil)

      :error ->
        cond do
          is_nil(mount) or is_nil(org_id) ->
            assign(socket, org_id: org_id, window_hours_param: window_hours, feed: nil, impersonation: :none, open_error: nil)

          true ->
            # R-B scope conjunct + T150 deny-on-read: a per-tenant activity drill-in requires
            # the account be in the operator's scope (§16.4a) AND a real impersonation session
            # for the target org (accountability). Scope is checked BEFORE the reason form.
            case Impersonation.gate_socket(socket, socket.assigns[:samen_operator_id], org_id) do
              :out_of_scope ->
                assign(socket, org_id: org_id, window_hours_param: window_hours, feed: nil, impersonation: :out_of_scope, open_error: nil)

              :denied ->
                assign(socket, org_id: org_id, window_hours_param: window_hours, feed: nil, impersonation: :denied, open_error: nil)

              :unavailable ->
                assign(socket, org_id: org_id, window_hours_param: window_hours, feed: nil, impersonation: :unavailable, open_error: nil)

              {:ok, _actor, _info} ->
                feed = ActivityReads.activity(mount, org_id, Keyword.put(opts, :window_hours, window_hours))
                assign(socket, org_id: org_id, window_hours_param: window_hours, feed: feed, impersonation: :active, open_error: nil)
            end
        end
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="operator-activity">
      <.app_shell>
        <:sidebar>
          <.operator_sidebar mount={@samen_mount} active={:activity} />
        </:sidebar>

        <.topbar title={gettext("Activity")} crumbs={[gettext("Operator plane"), gettext("Activity"), @org_id || "—"]}>
          <:actions>
            <a href="/operator/accounts" id="back-to-accounts" style="font-size:12px;color:#3B4CCA">{gettext("← Accounts")}</a>
          </:actions>
        </.topbar>

        <%= cond do %>
          <% @impersonation == :unavailable -> %>
            <div class="wrap" id="gate-unavailable">
              <.error_state class="gate-unavailable" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
            </div>
          <% @impersonation == :out_of_scope -> %>
            <div class="wrap">
              <div class="card" id="out-of-scope" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="not-in-scope">
                  {gettext("This account is not in your scope.")}
                </div>
                <p style="color:var(--muted);margin:10px 0 0;font-size:13px">
                  {gettext("Your operator assignment does not cover this tenant, so its activity is not available to you and no impersonation session can be opened for it.")}
                </p>
              </div>
            </div>
          <% @impersonation == :denied -> %>
            <div class="wrap">
              <div class="card" id="impersonation-required" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="no-session">
                  {gettext("Access denied — no active impersonation session for this tenant.")}
                </div>
                <p style="color:var(--muted);margin:10px 0 14px;font-size:13px">
                  {gettext("Reading one tenant's activity/audit feed is a per-tenant drill-in: it requires a short-TTL, reason-required impersonation session, recorded in the tenant's ledger.")}
                </p>
                <div :if={@open_error} id="open-error" style="color:#B42318;font-size:12px;margin-bottom:8px">
                  {@open_error}
                </div>
                <form phx-submit="open_session" id="open-session-form" style="display:flex;gap:8px;align-items:flex-start">
                  <input type="text" name="reason" id="session-reason-input"
                    placeholder={gettext("Reason (e.g. ticket #1234: what changed?)")}
                    style="flex:1;padding:8px 10px;border:1px solid #D0D5DD;border-radius:8px;font-size:13px" />
                  <button type="submit" id="start-session-btn" style="padding:8px 14px;border-radius:8px;background:#3B4CCA;color:#fff;font-size:13px">
                    {gettext("Start session")}
                  </button>
                </form>
              </div>
            </div>
          <% is_nil(@org_id) or is_nil(@feed) -> %>
            <div class="wrap">
              <div class="card" id="no-org" style="padding:22px 20px;color:var(--muted)">
                {gettext("No tenant org resolved.")}
              </div>
            </div>
          <% true -> %>
            <div class="wrap">
              <.token_blind_bar chip={gettext("object-refs + bounded diffs only · vault-routed values never resolved")}>
                <.sentence text={gettext("<b>What changed in this org?</b> Governance-tier rows (below, marked \"impersonation\") are token-blind by construction — no attribute value is ever written to them. History-tier rows can carry a vault-routed diff value; it renders as its token/class marker here, exactly as stored — this page never resolves it to plaintext.")} />
              </.token_blind_bar>

              <%!--
                Coverage caveat (T115 fix round 3 — the honesty defect the whole T115
                chain is about): the feed is NOT a complete org governance change-log.
                Four aud_event families carry no org-linkable field (see
                ActivityReads's moduledoc for the per-family reasoning) and are
                structurally excluded from the queries below. That exclusion must be
                visible HERE, on the screen the operator reads — not only in a code
                comment or a status summary nobody looking at this page will ever see.
              --%>
              <div
                id="coverage-caveat"
                class="card"
                style="margin-top:10px;padding:10px 14px;font-size:12px;line-height:1.5;color:var(--muted);border-color:#E5E7EB"
              >
                <.sentence text={gettext("<b>Coverage.</b> Includes impersonation writes, system events (webhook, file, notification, ticket, workflow, marketing), the approval lifecycle, and versioned diffs. <b>Does not include:</b> operator suspension, break-glass reveals, grant lifecycle & erasure, or record archival/restore — none of these carry an org-linkable field on the audit event log today.")}>
                  <:tag :let={words} name="b"><b style="color:inherit">{words}</b></:tag>
                </.sentence>
              </div>

              <div id="window-picker" style="margin-top:12px;font-size:12px;color:var(--muted)">
                {gettext("Window:")}
                <a
                  :for={{label, hours} <- [{"24h", 24}, {"7d", 168}, {"30d", 720}]}
                  href={"/operator/activity/#{@org_id}?window_hours=#{hours}"}
                  id={"window-#{hours}"}
                  style={"margin-left:8px;#{if @feed.window_hours == hours, do: "font-weight:700;color:#3B4CCA", else: "color:#3B4CCA"}"}
                >
                  {label}
                </a>
              </div>

              <div id="activity-feed" style="margin-top:14px">
                <div class="gtitle">
                  <h3>{gettext("Activity")}</h3>
                  <span class="n">{length(@feed.items)}</span>
                  <span class="lane">
                    {gettext("· impersonation + system + approval events + versioned change-log (partial governance coverage — see note above) · last %{window_hours}h", window_hours: @feed.window_hours)}
                  </span>
                </div>

                <%!-- A failed sub-query is named, not hidden: the feed below is PARTIAL, and an empty
                      feed with a failure is never "No changes in this window". --%>
                <.error_state
                  :if={Map.get(@feed, :failed, []) != []}
                  class="activity-error"
                  title={gettext("Part of this feed couldn't be loaded")}
                  body={failed_copy(@feed.failed)}
                  retry_event="retry_load"
                />

                <.empty_state
                  :if={@feed.items == [] and Map.get(@feed, :failed, []) == []}
                  class="activity-empty"
                  icon="🕘"
                  title={gettext("No changes in this window.")}
                  body={gettext("No governance events or versioned changes for this org in the selected window — try a wider window above.")}
                />

                <.data_table :if={@feed.items != []}>
                  <:head>
                    <th style="width:12%">{gettext("Tier")}</th>
                    <th style="width:14%">{gettext("Actor")}</th>
                    <th style="width:16%">{gettext("Action")}</th>
                    <th>{gettext("Resource / subject")}</th>
                    <th>{gettext("Diff / detail")}</th>
                    <th style="width:16%">{gettext("When")}</th>
                  </:head>
                  <tr :for={item <- @feed.items} class={"activity-row #{if item.impersonation?, do: "activity-impersonation"}"} id={item.id}>
                    <td class="a-tier">
                      <.pill variant={tier_variant(item.tier)}>{Samen.UI.Names.name(item.tier)}</.pill>
                    </td>
                    <td class="a-actor">
                      <%= if item.impersonation? do %>
                        <div class="acting-as-badge" id={"acting-as-#{item.id}"}>
                          <span class="pill pill-warn">{gettext("acting as tenant")}</span>
                        </div>
                        <div class="mono" style="font-size:11px;word-break:break-all">{gettext("operator %{actor_id}", actor_id: item.actor_id || "—")}</div>
                        <div class="mono" style="font-size:11px;color:var(--muted);word-break:break-all">{gettext("session %{session_id}", session_id: item.session_id || "—")}</div>
                        <div class="mono" style="font-size:11px;color:var(--muted);word-break:break-all">{gettext("tenant %{tenant_subject_id}", tenant_subject_id: item.tenant_subject_id || "—")}</div>
                      <% else %>
                        <span class="mono" style="font-size:11px">{short_id(item.actor_id)}</span>
                      <% end %>
                    </td>
                    <td class="a-action">{Samen.UI.Names.name(item.action)}</td>
                    <td class="a-object mono" style="font-size:11px;max-width:220px;overflow:auto">
                      {item.object_ref || "—"}
                    </td>
                    <td class="a-diff">
                      <%= if item.changes do %>
                        <div :for={{k, v} <- item.changes} class="mono" style="font-size:11px">
                          <b>{k}</b>: {inspect_change(v)}
                        </div>
                      <% end %>
                      <%!--
                        `detail` is a fixed, token-only, PII-reason-scanned-at-write
                        string (`Samen.PiiReasonScan` gates it BEFORE it ever reaches
                        `aud_event` in production — `Samen.AuditChain.Writer.write/2`).
                        This page renders it VERBATIM — exactly what T38's writer
                        stored, never re-touched, never resolved — the same "exactly
                        what the row stores" posture as every other field on this tier.
                      --%>
                      <div :if={item.detail} class="a-detail mono" style="font-size:11px;color:var(--muted);max-width:320px;overflow:auto">
                        {item.detail}
                      </div>
                      <span :if={!item.changes and !item.detail} style="color:var(--muted)">—</span>
                    </td>
                    <td class="a-when" style="color:var(--muted)">{ts(item.occurred_at)}</td>
                  </tr>
                </.data_table>
              </div>
            </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers (bounded enums/ids/masked-values only — never a resolved value) -

  defp failed_copy(failed) do
    names =
      failed
      |> Enum.map(&tier_name/1)
      |> Enum.join(", ")

    gettext("We couldn't load: %{names}. Nothing was lost — try again.", names: names)
  end

  defp tier_name(:impersonation), do: gettext("impersonation events")
  defp tier_name(:system), do: gettext("system events")
  defp tier_name(:approval), do: gettext("approval events")
  defp tier_name(:history), do: gettext("versioned changes")

  defp short_id(nil), do: "—"
  defp short_id(id), do: "#{String.slice(to_string(id), 0, 8)}…"

  defp tier_variant(:governance), do: "info"
  defp tier_variant(:history), do: "mut"
  defp tier_variant(_), do: "mut"

  # `v` is already the masked/class-marker representation from
  # `ActivityReads.mask_changes/2` (the literal `"••••"` string for a
  # vault-routed key, via `Samen.Type.VaultField.cast_stored/2`, or the stored
  # plain value otherwise) — render verbatim, never re-touch it.
  defp inspect_change(v) when is_binary(v), do: v
  defp inspect_change(nil), do: "—"
  defp inspect_change(v), do: inspect(v)

  defp ts(nil), do: "—"
  defp ts(%DateTime{} = dt), do: Samen.Format.datetime(dt, seconds: true)
  defp ts(other), do: to_string(other)
end
