defmodule Samen.Web.Operator.AgentHealthLive do
  @moduledoc """
  Framework OPERATOR / Agent oversight at `/operator/agents/:org_id` (ADR-047 §8/A5) —
  the per-definition health aggregates, the bounded run + turn log, and the **durable
  per-{org, definition} kill switch**, inherited by every vertical at 0 LOC via
  `samen_operator_routes/2`. The `Samen.Web.Operator.AutomationHealthLive` mirror, one
  plane over.

  ## The transcript is NOT rendered here — mask-by-OMISSION (ADR-047 §7.3)

  This is the load-bearing property of this surface, and it is enforced BELOW the
  template: `Samen.AI.Agent.Health` projects runs through an explicit token-only field
  list that does not contain `:transcript`, so the operator plane never holds the
  vault-routed value at all — not even as a `%Samen.Masked{}` to style. Everything
  rendered here is ids, enums, counts, durations, bounded error kinds and arg key NAMES
  (ADR-047 §6), so there is no `%Masked{}` branch and no reveal path on this page.

  The tenant's own `Samen.Web.AI.AgentLive` is where a transcript renders, on the tenant
  plane, through `Samen.Api.PiiResolution`. An operator who genuinely needs to read one
  crosses over by impersonation, where the ordinary two-plane rule (and any reveal grant)
  applies — never by a second projection here. Sabotage 261 puts the transcript into this
  projection and the named omission test flips.

  ## The kill switch is a CROSS-ORG operator action, now NARROWED

  A2/A3's rate trip threw the HOST-level switch, so one tenant crossing its own threshold
  stopped agent runs for every tenant. A5 makes the trip a durable row per
  `{org, definition}` (`Samen.AI.Agent.Kill`) and this surface is where a human throws
  and clears it. `Samen.AI.Agent.Health` gates every read/write on the operator role
  (`may_view?/1` / `may_manage?/1`) in application code before `authorize?: false`, the
  `Samen.OperatorPlane` idiom — a tenant-scoped Ash policy cannot express "any org, gated
  by operator role instead".

  Per-tenant drill-in accountability is the SAME floor `AutomationHealthLive` carries:
  the scope conjunct (§16.4a) plus a REAL, reason-required impersonation session (T150 on
  read, T154 on write), re-consulted on the write path rather than trusted from the last
  render.

  ## "Not wired" is not "nothing to show" (A6 — the A5 verifier's R-A5-4)

  This page is inherited at 0 LOC by every host mounting `samen_operator_routes/2`,
  including hosts that never wired the agent-plane repo seams (`pawchart`). Until A6 those
  reads rescued to `[]` and the page rendered the positive claim *"No agent runs for this
  org"* from a surface structurally incapable of reading one — the fail-honest contract
  (ADR-014/024/026) inverted on a display. `Samen.AI.Agent.Health.availability/0` now
  answers the question once and this page renders an explicit **agent plane not wired**
  state instead of an empty success. The same distinction applies one level down: an
  UNREADABLE kill row renders `kill state unreadable`, never `active`, because the breaker
  is meanwhile refusing every run of that definition fail-CLOSED. Sabotages 265/266.

  ## What the calls cost

  The cost section (`Samen.AI.Agent.Health.costs/3`) reads the model-call rows, not the agent tables, so it stands on a host without
  an agent plane too. A call with no configured price is named and counted, never shown as 0; "not recorded", "price table not
  valid" and "could not be read" are three different messages.

  ADR-042 Class B: every read renders from `mount`/`load` with JS off; kill/re-arm are
  `phx-click` writes.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Operator.Live

  alias Samen.AI.Agent.Health
  alias Samen.AI.Cost
  alias Samen.OperatorPlane.Actor
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Operator
  alias Samen.Web.Operator.Impersonation

  @impl true
  def mount(params, session, socket) do
    socket =
      socket
      |> assign_mount(session)
      |> Impersonation.assign_identity(session, params)

    org_id = Map.get(params, "org_id")
    {:ok, LoadOnce.mounted(socket, session, org_id, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = Map.get(params, "org_id") || socket.assigns[:target_org_id]
    {:noreply, LoadOnce.params(socket, org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, target_org_id, opts \\ []) do
    mount = socket.assigns[:samen_mount]
    operator_org_id = mount && Operator.org_id(mount)
    operator = mount && operator_actor(mount)

    base =
      [
        no_org: is_nil(operator_org_id),
        impersonation: :none,
        target_org_id: target_org_id,
        operator: operator,
        agent_plane: Health.availability(),
        summary: [],
        runs: [],
        turns: [],
        costs: {:error, :unavailable},
        # which active-session reads FAILED (an outage): rendered as the kit error state + retry, never as an empty state
        read_errors: [],
        selected_run: Keyword.get(opts, :selected_run),
        action_error: Keyword.get(opts, :action_error),
        session_info: nil,
        open_error: nil
      ]

    cond do
      is_nil(operator_org_id) or is_nil(target_org_id) ->
        assign(socket, base)

      true ->
        case Impersonation.gate_socket(socket, socket.assigns[:samen_operator_id], target_org_id) do
          {:ok, _actor, info} ->
            summary = Health.summary(operator, target_org_id)
            runs = Health.runs(operator, target_org_id, limit: 50)
            turns = fetch_turns(operator, target_org_id, Keyword.get(opts, :selected_run))

            assign(
              socket,
              base
              |> Keyword.merge(
                impersonation: :active,
                summary: rows(summary),
                runs: rows(runs),
                turns: rows(turns),
                costs: Health.costs(operator, target_org_id),
                read_errors: failed_reads(summary: summary, runs: runs, turns: turns),
                session_info: info
              )
            )

          :out_of_scope ->
            assign(socket, Keyword.put(base, :impersonation, :out_of_scope))

          :denied ->
            assign(socket, Keyword.put(base, :impersonation, :denied))

          :unavailable ->
            assign(socket, Keyword.put(base, :impersonation, :unavailable))
        end
    end
  end

  @impl true
  def handle_event("open_session", %{"reason" => reason}, socket) do
    target_org_id = socket.assigns[:target_org_id]

    case Impersonation.open_from_socket(socket, target_org_id, reason) do
      {:ok, _session} -> {:noreply, load(socket, target_org_id)}
      {:error, reason} -> {:noreply, assign(socket, open_error: open_error_copy(reason))}
    end
  end

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns[:target_org_id], selected_run: socket.assigns[:selected_run])}

  def handle_event("select_run", %{"id" => run_id}, socket),
    do: {:noreply, load(socket, socket.assigns[:target_org_id], selected_run: run_id)}

  def handle_event("kill", %{"agent" => agent}, socket), do: switch(socket, :kill, agent)
  def handle_event("rearm", %{"agent" => agent}, socket), do: switch(socket, :rearm, agent)

  # The kill/re-arm WRITE re-consults the impersonation + scope gate HERE rather than
  # trusting the last render (the T154 rule): the handler is reachable via a crafted
  # `phx-click` on a denied/out-of-scope state, and scope subtracts on writes as on reads.
  defp switch(socket, action, agent) do
    target_org_id = socket.assigns[:target_org_id]

    case Impersonation.gate_socket(socket, socket.assigns[:samen_operator_id], target_org_id) do
      denied when denied in [:denied, :out_of_scope, :unavailable] ->
        {:noreply, load(socket, target_org_id)}

      {:ok, _actor, _info} ->
        operator = socket.assigns[:operator]

        result =
          if action == :kill,
            do: Health.kill(operator, target_org_id, agent),
            else: Health.rearm(operator, target_org_id, agent)

        case result do
          :ok ->
            {:noreply, load(socket, target_org_id, selected_run: socket.assigns[:selected_run])}

          {:error, reason} ->
            {:noreply, assign(socket, action_error: error_copy(reason))}
        end
    end
  end

  defp rows({:ok, rows}), do: rows
  defp rows(_failed), do: []

  defp failed_reads(results), do: for({name, {:error, _}} <- results, do: name)

  # No run selected is an honest empty `{:ok, []}`; a selected run whose turns could not be read is the error.
  defp fetch_turns(_operator, _org_id, nil), do: {:ok, []}

  # A `select_run` id that is not a UUID (a crafted phx-click) names no run: "no such run" (empty), never an outage.
  defp fetch_turns(operator, org_id, run_id) when is_binary(run_id) do
    case Ecto.UUID.cast(run_id) do
      {:ok, uuid} -> Health.turns(operator, org_id, uuid)
      :error -> {:ok, []}
    end
  end

  defp fetch_turns(_operator, _org_id, _run_id), do: {:ok, []}

  defp open_error_copy(:reason_required), do: gettext("A reason for access is required.")
  defp open_error_copy(:not_authorized), do: gettext("Your operator role may not open an impersonation session.")
  defp open_error_copy({:pii_shaped_reason, _}), do: gettext("The reason must name the ticket, not the person.")
  defp open_error_copy(_), do: gettext("The impersonation session could not be opened.")

  defp error_copy(:not_authorized), do: gettext("You do not have permission to manage agents for this org.")
  defp error_copy(_other), do: gettext("That action could not be completed.")

  defp operator_actor(%Mount{} = mount) do
    scope = Operator.scope(mount)
    role = scope.actor[:role]
    id = scope.actor[:id] || "operator"

    op_role =
      case role do
        r when r in [:owner, :admin] -> :operator_admin
        :member -> :operator_support
        _ -> :operator_readonly
      end

    Actor.new(to_string(id), op_role)
  end

  defp operator_actor(_), do: nil

  defp ts(nil), do: "—"
  defp ts(%DateTime{} = dt), do: Samen.Format.datetime(dt, seconds: true)
  defp ts(other), do: to_string(other)

  defp counts_str(map) when map == %{}, do: "—"

  defp counts_str(map) when is_map(map),
    do: map |> Enum.sort_by(fn {k, _v} -> to_string(k) end) |> Enum.map_join(" · ", fn {k, v} -> "#{Samen.UI.Names.name(k)}: #{v}" end)

  defp counts_str(_), do: "—"

  attr(:costs, :any, required: true)

  defp cost_section(%{costs: {:error, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <div id="ai-cost" style="margin-top:22px" data-cost-state={@reason}>
      <div class="gtitle"><h3>{gettext("Cost of AI calls")}</h3></div>
      <.error_state :if={@reason not in [:not_recorded, :invalid_prices]} class="ai-cost-read-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
      <p :if={@reason == :not_recorded} id="ai-cost-not-recorded" style="color:var(--muted);font-size:13px">
        <.sentence text={gettext("This host does not record its model calls, so their cost is unknown. Set <code>:samen_ai_model_call_repo</code> to record them.")}>
          <:tag :let={words} name="code"><span class="mono">{words}</span></:tag>
        </.sentence>
      </p>
      <p :if={@reason == :invalid_prices} id="ai-cost-invalid-prices" style="color:var(--red);font-size:13px">
        <.sentence text={gettext("The price table of this host is not valid, so no cost can be shown. Check <code>prices:</code> under <code>Samen.AI.Trace</code> in its configuration.")}>
          <:tag :let={words} name="code"><span class="mono">{words}</span></:tag>
        </.sentence>
      </p>
    </div>
    """
  end

  defp cost_section(%{costs: {:ok, cost}} = assigns) do
    assigns = assign(assigns, :cost, cost)

    ~H"""
    <div id="ai-cost" style="margin-top:22px" data-cost-state="ok">
      <div class="gtitle">
        <h3>{gettext("Cost of AI calls")}</h3>
        <span class="n">{@cost.total.calls}</span>
      </div>
      <p style="color:var(--muted);font-size:12px;margin:0 0 8px">
        {gettext("%{from} to %{to}, days in UTC, from the recorded calls and the configured prices.", from: Samen.Format.date(@cost.from), to: Samen.Format.date(@cost.to))}
      </p>

      <.empty_state :if={@cost.total.calls == 0} class="ai-cost-empty" icon="◎" title={gettext("No AI calls in this period.")} body="" />

      <div :if={@cost.unpriced != []} id="ai-cost-unpriced" class="card" style="padding:10px 14px;margin-bottom:10px;font-size:13px">
        <.sentence text={gettext("<b>No price configured</b> for these calls, so the amounts below leave them out:")} />
        <ul style="margin:6px 0 0 18px">
          <li :for={u <- @cost.unpriced}>
            <span class="mono">{u.model || gettext("model not known")}</span> ({u.provider || gettext("provider not known")}): {calls(u.calls)}
          </li>
        </ul>
      </div>

      <p :if={@cost.total.cache_write_unknown > 0} id="ai-cost-cache-unknown" style="color:var(--muted);font-size:13px;margin:0 0 8px">
        {gettext("%{calls} did not record how many tokens were written to the prompt cache. All their input is priced at the input rate, so the provider may have billed a different amount for it.", calls: calls(@cost.total.cache_write_unknown))}
      </p>

      <.data_table :if={@cost.total.calls > 0}>
        <:head>
          <th>{gettext("Agent")}</th>
          <th>{gettext("Cost")}</th>
          <th>{gettext("Not in the cost")}</th>
          <th>{gettext("Calls")}</th>
          <th>{gettext("Tokens in/out")}</th>
        </:head>
        <.cost_row :for={a <- @cost.agents} class="ai-cost-agent" name={a.agent || gettext("Outside an agent")} line={a} currency={@cost.currency} />
        <.cost_row class="ai-cost-total" name={gettext("Total")} line={@cost.total} currency={@cost.currency} />
      </.data_table>

      <div :if={@cost.by_day != []} id="ai-cost-days" style="margin-top:12px">
        <.data_table>
          <:head>
            <th>{gettext("Day")}</th>
            <th>{gettext("Cost")}</th>
            <th>{gettext("Not in the cost")}</th>
            <th>{gettext("Calls")}</th>
            <th>{gettext("Tokens in/out")}</th>
          </:head>
          <.cost_row :for={d <- @cost.by_day} class="ai-cost-day" name={Date.to_iso8601(d.day)} line={d} currency={@cost.currency} />
        </.data_table>
      </div>
    </div>
    """
  end

  attr(:class, :string, required: true)
  attr(:name, :string, required: true)
  attr(:line, :map, required: true)
  attr(:currency, :string, default: nil)

  defp cost_row(assigns) do
    ~H"""
    <tr class={@class}>
      <td class="c-name">{@name}</td>
      <td class="c-cost">{cost_text(@line, @currency)}</td>
      <td class="c-left-out" style="color:var(--muted)">{left_out(@line)}</td>
      <td class="c-calls">{@line.calls}</td>
      <td class="c-tokens">{@line.input_tokens}/{@line.output_tokens}<span :if={@line.cached_input_tokens > 0}> {gettext("+%{cached_input_tokens} cached", cached_input_tokens: @line.cached_input_tokens)}</span></td>
    </tr>
    """
  end

  # No amount without a priced call: the reason stands in its place, never a 0.
  defp cost_text(%{cost: nil, unpriced: n}, _currency) when n > 0, do: gettext("no price configured")
  defp cost_text(%{cost: nil, uncounted: n}, _currency) when n > 0, do: gettext("not known")
  defp cost_text(%{cost: nil}, _currency), do: gettext("none (simulated)")
  defp cost_text(%{cost: cost}, currency), do: Cost.format(cost, currency)

  defp left_out(line) do
    [{line.unpriced, gettext("without a price")}, {line.uncounted, gettext("without a token count")}, {line.simulated, gettext("simulated")}]
    |> Enum.filter(fn {n, _why} -> n > 0 end)
    |> Enum.map_join(" · ", fn {n, why} -> "#{calls(n)} #{why}" end)
    |> case do
      "" -> "—"
      text -> text
    end
  end

  defp calls(n), do: ngettext("%{count} call", "%{count} calls", n)

  @impl true
  def render(assigns) do
    ~H"""
    <div id="operator-agent-health">
      <.app_shell>
        <:sidebar>
          <.operator_sidebar mount={@samen_mount} active={:agents} />
        </:sidebar>

        <.topbar title={gettext("Agent health")} crumbs={[gettext("Operator plane"), gettext("Agents")]}>
          <:actions>
            <a :if={@target_org_id} href="/operator/accounts" id="back-to-accounts-from-agents" style="font-size:12px;color:#3B4CCA">
              {gettext("← Accounts")}
            </a>
          </:actions>
        </.topbar>

        <div class="wrap">
          <%= cond do %>
            <% @no_org -> %>
              <div class="card" id="no-org" style="padding:22px 20px;color:var(--muted)">{gettext("No operator org resolved.")}</div>
            <% is_nil(@target_org_id) -> %>
              <div class="card" id="no-target-org" style="padding:22px 20px;color:var(--muted)">
                {gettext("Open an account (Operator plane → Accounts) and follow \"Agent health →\" to inspect a tenant's agent runs.")}
              </div>
            <% @impersonation == :unavailable -> %>
              <div id="gate-unavailable">
                <.error_state class="gate-unavailable" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
              </div>
            <% @impersonation == :out_of_scope -> %>
              <div class="card" id="out-of-scope" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="not-in-scope">{gettext("This account is not in your scope.")}</div>
                <p style="color:var(--muted);margin:10px 0 0;font-size:13px">
                  {gettext("Your operator assignment does not cover this tenant, so its agent health is not available to you and no impersonation session can be opened for it.")}
                </p>
              </div>
            <% @impersonation == :denied -> %>
              <div class="card" id="impersonation-required" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="no-session">
                  {gettext("Access denied — no active impersonation session for this tenant.")}
                </div>
                <p style="color:var(--muted);margin:10px 0 14px;font-size:13px">
                  {gettext("Inspecting (and stopping) one tenant's agents is a per-tenant drill-in: it requires a short-TTL, reason-required impersonation session, recorded in the tenant's audit ledger.")}
                </p>
                <div :if={@open_error} id="open-error" style="color:#B42318;font-size:12px;margin-bottom:8px">{@open_error}</div>
                <form phx-submit="open_session" id="open-session-form" style="display:flex;gap:8px;align-items:flex-start">
                  <input type="text" name="reason" id="session-reason-input"
                    placeholder={gettext("Reason (e.g. ticket #1234: runaway agent)")}
                    style="flex:1;padding:8px 10px;border:1px solid #D0D5DD;border-radius:8px;font-size:13px" />
                  <button type="submit" id="start-session-btn" style="padding:8px 14px;border-radius:8px;background:#3B4CCA;color:#fff;font-size:13px">
                    {gettext("Start session")}
                  </button>
                </form>
              </div>
            <% @agent_plane == :unavailable -> %>
              <div class="card" id="agent-plane-unavailable" data-agent-plane="unavailable" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="agent-plane-not-wired">
                  {gettext("Agent plane not wired on this host — no agent data can be read.")}
                </div>
                <p style="color:var(--muted);margin:10px 0 0;font-size:13px">
                  <.sentence text={gettext("This page is inherited by every host that mounts the operator workspace, but this one has not configured the agent-plane repo seams (<code>:samen_ai_agent_run_repo</code> / <code>:samen_ai_agent_turn_repo</code> / <code>:samen_ai_agent_kill_repo</code>), so agent runs, turns and kill state are <b>unreadable here</b> — not absent. This is deliberately <b>not</b> an empty state: a surface that cannot read must never claim it read nothing (ADR-014/024/026 fail-honest; ADR-047 §6).")}>
                    <:tag :let={words} name="code"><span class="mono">{words}</span></:tag>
                  </.sentence>
                </p>
              </div>
              <.cost_section costs={@costs} />
            <% true -> %>
              <div :if={@session_info} id="session-accountability" class="card" style="padding:10px 14px;margin-bottom:12px;font-size:12px;color:var(--muted)">
                <Samen.Web.Operator.SessionLine.session_line info={@session_info} text={gettext("<b>Impersonation session.</b> operator <operator/> · reason: <reason/> · expires <expires/>")} />
              </div>

              <.token_blind_bar chip={gettext("run + turn log are bounded ids/enums only · no transcript, no vault token")}>
                <.sentence text={gettext("<b>Token-blind observability — and no transcript.</b> The operator plane sees ids, enums, counts, durations, bounded error kinds and tool-arg key NAMES. A run's transcript is vault-routed tenant data and is <b>not projected to this plane at all</b> (ADR-047 §7.3, mask-by-omission) — never rendered here, masked or otherwise.")} />
              </.token_blind_bar>

              <div :if={@action_error} id="action-error" class="card" style="padding:12px 16px;margin-top:12px;color:#B42318;border-color:#F4B4AC">
                {@action_error}
              </div>

              <div id="agent-definition-health" style="margin-top:14px">
                <div class="gtitle">
                  <h3>{gettext("Agent definitions")}</h3>
                  <span class="n">{length(@summary)}</span>
                </div>

                <.error_state :if={:summary in @read_errors} class="agent-read-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />

                <.empty_state
                  :if={@summary == [] and :summary not in @read_errors}
                  class="agent-empty"
                  icon="◎"
                  title={gettext("No agent runs for this org.")}
                  body={gettext("Nothing to observe yet — a run will show up here as soon as one starts.")}
                />

                <.data_table :if={@summary != []}>
                  <:head>
                    <th>{gettext("Agent")}</th>
                    <th>{gettext("Kill switch")}</th>
                    <th>{gettext("Runs")}</th>
                    <th>{gettext("By state")}</th>
                    <th>{gettext("Error kinds")}</th>
                    <th>{gettext("Awaiting approval")}</th>
                    <th>{gettext("Tool calls")}</th>
                    <th>{gettext("Tokens")}</th>
                    <th>{gettext("Last run")}</th>
                    <th></th>
                  </:head>
                  <tr :for={a <- @summary} class="agent-row" id={"agent-#{a.agent}"}>
                    <td class="a-name">{a.agent}</td>
                    <td class="a-killed" data-kill-state={a.kill_state}>
                      <span :if={a.kill_state == :killed} class="pill pill-killed" id={"killed-badge-#{a.agent}"}>{gettext("killed (%{kill_reason})", kill_reason: a.kill_reason)}</span>
                      <span :if={a.kill_state == :active}>{gettext("active")}</span>
                      <span :if={a.kill_state == :unknown} class="pill pill-killed" id={"kill-unknown-#{a.agent}"}>
                        {gettext("kill state unreadable — runs are being refused fail-closed")}
                      </span>
                    </td>
                    <td class="a-total">{a.total_runs}</td>
                    <td class="a-by-state">{counts_str(a.run_counts)}</td>
                    <td class="a-by-error">{counts_str(a.error_kind_counts)}</td>
                    <td class="a-awaiting">{a.awaiting_approval}</td>
                    <td class="a-tools">{a.tool_calls}</td>
                    <td class="a-tokens">{a.tokens}<span :if={Map.get(a, :cached_tokens, 0) > 0} class="a-cached"> {gettext("+%{count} cached", count: Map.get(a, :cached_tokens, 0))}</span></td>
                    <td class="a-last" style="color:var(--muted)">{ts(a.last_run_at)}</td>
                    <td class="a-actions">
                      <button :if={a.kill_state == :active} class="btn btn-kill" id={"kill-#{a.agent}"} phx-click="kill" phx-value-agent={a.agent}
                        data-confirm={gettext("Stop this agent for this tenant? Running runs stop at their next turn boundary.")}>
                        {gettext("Kill")}
                      </button>
                      <button :if={a.kill_state == :killed} class="btn btn-rearm" id={"rearm-#{a.agent}"} phx-click="rearm" phx-value-agent={a.agent}>
                        {gettext("Re-arm")}
                      </button>
                    </td>
                  </tr>
                </.data_table>
              </div>

              <.cost_section costs={@costs} />

              <div id="agent-run-log" style="margin-top:22px">
                <div class="gtitle">
                  <h3>{gettext("Recent runs")}</h3>
                  <span class="n">{length(@runs)}</span>
                </div>

                <.error_state :if={:runs in @read_errors} class="agent-run-read-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />

                <.empty_state :if={@runs == [] and :runs not in @read_errors} class="agent-run-empty" icon="✓" title={gettext("No runs recorded.")}
                  body={gettext("Queued, running, parked, and terminal runs appear here as agents dispatch.")} />

                <.data_table :if={@runs != []}>
                  <:head>
                    <th>{gettext("State")}</th>
                    <th>{gettext("Agent")}</th>
                    <th>{gettext("Run id")}</th>
                    <th>{gettext("Turn")}</th>
                    <th>{gettext("Error")}</th>
                    <th>{gettext("Tool calls")}</th>
                    <th>{gettext("Tokens")}</th>
                    <th>{gettext("Started")}</th>
                    <th></th>
                  </:head>
                  <tr :for={r <- @runs} class="agent-run-row" id={"run-#{r.id}"}>
                    <td class="r-state"><span class={"pill pill-#{r.state}"}>{Samen.UI.Names.name(r.state)}</span></td>
                    <td class="r-agent">{r.agent}</td>
                    <td class="r-id mono" style="max-width:220px;overflow:auto">{r.id}</td>
                    <td class="r-turn">{r.current_turn}/{r.max_turns}</td>
                    <td class="r-error" style="color:#B42318">{Samen.UI.Names.name(r.error_kind)}</td>
                    <td class="r-tools">{r.tool_calls_used}</td>
                    <td class="r-tokens">{r.input_tokens_used}/{r.output_tokens_used}<span :if={Map.get(r, :cached_input_tokens_used, 0) > 0} class="r-cached"> {gettext("+%{count} cached", count: Map.get(r, :cached_input_tokens_used, 0))}</span></td>
                    <td class="r-started" style="color:var(--muted)">{ts(r.started_at)}</td>
                    <td><button class="btn-turns" id={"turns-#{r.id}"} phx-click="select_run" phx-value-id={r.id}>{gettext("Turns")}</button></td>
                  </tr>
                </.data_table>
              </div>

              <div :if={@selected_run} id="agent-turn-log" style="margin-top:22px">
                <div class="gtitle">
                  <h3>{gettext("Turn log")}</h3>
                  <span class="n">{length(@turns)}</span>
                </div>

                <.data_table :if={@turns != []}>
                  <:head>
                    <th>#</th>
                    <th>{gettext("Status")}</th>
                    <th>{gettext("Tool")}</th>
                    <th>{gettext("Arg keys")}</th>
                    <th>{gettext("Error")}</th>
                    <th>{gettext("Tokens")}</th>
                    <th>{gettext("Duration (ms)")}</th>
                    <th>{gettext("Provider")}</th>
                  </:head>
                  <tr :for={t <- @turns} class="turn-row" id={"turn-#{t.id}"}>
                    <td>{t.turn_index}</td>
                    <td class="t-status">{Samen.UI.Names.name(t.status)}</td>
                    <td class="t-tool">{t.tool_kind || "—"}</td>
                    <td class="t-argkeys mono">{Enum.join(t.arg_keys, ", ")}</td>
                    <td class="t-error" style="color:#B42318">{Samen.UI.Names.name(t.error_kind)}</td>
                    <td>{t.input_tokens}/{t.output_tokens}<span :if={Map.get(t, :cached_input_tokens, 0) > 0} class="t-cached"> {gettext("+%{count} cached", count: Map.get(t, :cached_input_tokens, 0))}</span></td>
                    <td>{t.duration_ms}</td>
                    <td>
                      {t.provider || "—"}
                      <span :if={t.simulated} class="pill pill-sim">{gettext("SIMULATED")}</span>
                    </td>
                  </tr>
                </.data_table>

                <.error_state :if={:turns in @read_errors} class="turn-read-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />

                <.empty_state :if={@turns == [] and :turns not in @read_errors} class="turn-empty" icon="·" title={gettext("No turns for that run.")} body="" />
              </div>
          <% end %>
        </div>
      </.app_shell>
    </div>
    """
  end
end
