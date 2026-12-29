defmodule Samen.Web.Tenant.AnalyticsLive do
  @moduledoc false
  # P17 (ADR-045 §3) — the framework TENANT own-org analytics surface: a floored, org-scoped
  # activation view a tenant sees over its OWN org, inherited by any vertical at ≈0 LOC by
  # mounting this LiveView under a tenant `live_session` (the `{Samen.Web.TenantAuthz,
  # :require_tenant}` on_mount + `Samen.Web.CurrentOrg` org resolution — the same seam the
  # flags/billing/crm tenant surfaces mount through).
  #
  # It reads ONLY through `Samen.Web.Tenant.AnalyticsReads`, so every property proven there
  # holds here: org-scoped from the AUTHENTICATED scope (never `?org=`), the shipped
  # k-anonymity floor REUSED (a below-floor stage renders `⊘`, never a raw count), role-gated
  # (a masked `:member` gets insight-without-PII; an org-less caller gets the empty state).
  # Token-blind by construction — every rendered value is a bounded stage label or a count /
  # `⊘`; no vault field, no `Samen.Vault`/`PiiResolution` call, no `%Masked{}` branch.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI, only: [error_state: 1]

  alias Samen.Aggregate.Suppressed
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.TenantActor
  alias Samen.Web.Tenant.AnalyticsReads
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id) |> LoadOnce.mounted(session, org_id, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    assign(socket, funnel: [], suppressed_count: 0, org_id: nil, load_error: nil, acting_scope: nil, actor_state: :ok)
  end

  # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never `Mount.scope/2`'s fixed
  # `:member`. A denial or a failed lookup is a STATE of the page: nothing is read. (The read's own role gate,
  # `AnalyticsReads.can_query?/1`, then judges the REAL role: a viewer sees the empty state.)
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id),
    do: assign(socket, funnel: [], suppressed_count: 0, org_id: org_id, load_error: nil)

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns[:samen_mount]
    # A FAILED rollup read is the error state (retry), never "No own-org activation data yet".
    {funnel, load_error} =
      case AnalyticsReads.funnel_result(mount, scope) do
        {:ok, funnel} -> {funnel, nil}
        {:error, :unavailable} -> {[], Samen.Web.Reads.Guard.message()}
      end

    assign(socket,
      funnel: funnel,
      suppressed_count: AnalyticsReads.suppressed_count(funnel),
      org_id: org_id,
      load_error: load_error
    )
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="tenant-analytics">
      <h2>{gettext("Your organization · activation")}</h2>
      <p class="lane">
        <Samen.UI.sentence text={gettext("Aggregate over your OWN org only. A stage reached by fewer than the k-anonymity floor is suppressed (<code>⊘</code>) so no single person can be re-identified — the framework never un-suppresses, and never exposes an individual.")}>
          <:tag :let={words} name="code"><span class="mono">{words}</span></:tag>
        </Samen.UI.sentence>
      </p>

      <.actor_refused :if={@actor_state in [:denied, :unavailable]} state={@actor_state} title={gettext("Analytics")} nothing={gettext("there is no analytics to show")} />

      <.error_state :if={@load_error} class="analytics-error" body={@load_error} retry_event="retry_load" />

      <p :if={@funnel == [] and is_nil(@load_error) and @actor_state == :ok} id="analytics-empty" class="empty">
        {gettext("No own-org activation data yet, or analytics is not available for your role.")}
      </p>

      <table :if={@funnel != []} id="funnel-table">
        <thead>
          <tr>
            <th>{gettext("Stage")}</th>
            <th>{gettext("People reached")}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @funnel} id={"stage-#{row.stage}"} class="funnel-row">
            <td class="f-stage">{stage_label(row.stage)}</td>
            <td class="f-count">{cell(row.actor_count)}</td>
          </tr>
        </tbody>
      </table>

      <p :if={@suppressed_count > 0} id="supp-note" class="supp">
        {gettext("%{suppressed_count} stage(s) below the k-anonymity floor — suppressed to prevent re-identification.", suppressed_count: @suppressed_count)}
      </p>
    </div>
    """
  end

  defp stage_label("signup"), do: gettext("Signed up")
  defp stage_label("first_run"), do: gettext("First run completed")
  defp stage_label("first_record"), do: gettext("First record created")
  defp stage_label(other), do: Samen.UI.Names.name(other)

  # Token-blind cell: a %Suppressed{} renders ⊘, NEVER the withheld value.
  defp cell(%Suppressed{}), do: "⊘"
  defp cell(n) when is_integer(n), do: Integer.to_string(n)
  defp cell(other), do: to_string(other)
end
