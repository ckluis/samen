defmodule Samen.Web.Automation.Live do
  @moduledoc false
  # Shared AUTOMATION LiveView helpers (ADR-039 §12 done-criterion 4; T118): mount
  # assignment (re-exported from `Samen.Web.Live`), the `writable?/1` posture, the sidebar, the addresses of the pages, and the
  # parts the run pages share.
  #
  # ## Tenant plane only (INV-2)
  #
  # Unlike `Samen.Web.Flags.Live` (which the `writable?/1` shape is modeled on), THIS
  # surface is never mounted on the operator plane at all — `samen_automation_routes/3`
  # offers no `:plane` option (see its moduledoc). `writable?/1` is kept for the same
  # defensive-posture reason every other module `Live` keeps it (a belt-and-suspenders
  # UI guard alongside the kernel's own `OrgScope` + `RoleAtLeast :member` enforcement)
  # even though the only mount this framework ships is already tenant.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  @doc "Read the mount out of the session (see `Samen.Web.Live.assign_mount/2`)."
  defdelegate assign_mount(socket, session), to: Samen.Web.Live

  @doc """
  Whether write AFFORDANCES (new/edit/pause/resume/run-now) are OFFERED on this
  mount. POSTURE only — the kernel enforces regardless (`OrgScope` +
  `RoleAtLeast :member` on every workflow write; `NonPiiPredicates` refuses an
  ineligible condition/interpolation key at the write boundary either way).
  """
  def writable?(%Samen.Web.Mount{plane: %{kind: :operator}}), do: false
  def writable?(_), do: true

  @doc "Where this app mounts the automation pages: the host's own label, else its route, else `/automation`."
  @spec path(Samen.Web.Mount.t()) :: String.t()
  def path(mount), do: Samen.Web.Mount.label(mount, :automation_path, nil) || mounted_path(mount) || "/automation"

  @doc "The path of the automation pages when the router of the page serves them, else `nil`."
  @spec mounted_path(Samen.Web.Mount.t()) :: String.t() | nil
  def mounted_path(mount), do: mount |> Samen.Web.Mount.label(Samen.UI.Nav.router_label(), nil) |> Samen.UI.Routes.for() |> Samen.UI.Routes.path(:automation)

  @doc "The list of workflows, in the organisation."
  @spec list_path(Samen.Web.Mount.t(), String.t() | nil) :: String.t()
  def list_path(mount, org_id), do: in_org(path(mount), org_id)

  @doc "The editor of a workflow, or of a new one for `nil`."
  @spec editor_path(Samen.Web.Mount.t(), String.t() | nil, String.t() | nil) :: String.t()
  def editor_path(mount, org_id, nil), do: in_org("#{path(mount)}/new", org_id)
  def editor_path(mount, org_id, workflow_id), do: in_org("#{path(mount)}/edit/#{workflow_id}", org_id)

  @doc "The page of a run, in the organisation."
  @spec run_path(Samen.Web.Mount.t(), String.t() | nil, String.t()) :: String.t()
  def run_path(mount, org_id, run_id), do: in_org("#{path(mount)}/runs/#{run_id}", org_id)

  @doc "The list of runs, of one workflow when it is given."
  @spec runs_path(Samen.Web.Mount.t(), String.t() | nil, String.t() | nil) :: String.t()
  def runs_path(mount, org_id, workflow_id \\ nil), do: in_org("#{path(mount)}/runs", org_id, if(workflow_id, do: [workflow: workflow_id], else: []))

  @doc "The page of the decisions that wait for the person."
  @spec decisions_path(Samen.Web.Mount.t(), String.t() | nil) :: String.t()
  def decisions_path(mount, org_id), do: in_org("#{path(mount)}/decisions", org_id)

  defp in_org(path, org_id, more \\ []) do
    case List.wrap(org_id && {:org, org_id}) ++ more do
      [] -> path
      query -> path <> "?" <> URI.encode_query(query)
    end
  end

  attr :said, :any, required: true, doc: "`{:ok | :error, text}` of the last click, or nil"

  @doc """
  What became of the last click, read out by a screen reader and given the focus, since the button that was pressed may be gone. A form
  moves the focus to `#run-answer` as it is sent, because LiveView gives it back to where it was then.
  """
  def said(assigns) do
    ~H"""
    <div id="run-answer" class="wf-answer" tabindex="-1">
      <div :if={@said} class="wrap" style="margin-bottom:0">
        <div
          id="run-said"
          class={["card", elem(@said, 0) == :error && "form-error"]}
          role={if elem(@said, 0) == :error, do: "alert", else: "status"}
          tabindex="-1"
          phx-mounted={Phoenix.LiveView.JS.focus()}
          style={"padding:10px 14px;font-size:12px;color:" <> if(elem(@said, 0) == :error, do: "var(--bad, #b91c1c)", else: "#0a7a3d")}
        >
          <%= for part <- List.wrap(elem(@said, 1)) do %>{part}<% end %>
        </div>
      </div>
    </div>
    """
  end

  attr :run, :any, required: true

  @doc "The state of a run as a pill."
  def run_state(assigns) do
    assigns = assign(assigns, :pill, Samen.Web.Automation.RunText.state(assigns.run))

    ~H"""
    <Samen.UI.pill variant={elem(@pill, 0)}>{elem(@pill, 1)}</Samen.UI.pill>
    """
  end

  attr :mount, Samen.Web.Mount, required: true
  attr :org_id, :string, default: nil
  attr :active, :atom, default: :automation
  attr :return_to, :string, default: nil

  @doc "The tenant automation-builder sidebar — workspace header + the Settings nav group."
  def automation_sidebar(assigns) do
    ~H"""
    <Samen.UI.sidebar
      title={Samen.Web.CurrentOrg.name(@mount, @org_id)}
      subtitle={gettext("Settings")}
      logo={Samen.Web.Mount.label(@mount, :glyph, "S")}
      logo_style={Samen.Web.Mount.label(@mount, :crm_logo_style, "background:linear-gradient(150deg,#3B4CCA,#5B6EE8)")}
    >
      <:switcher>
        <Samen.Web.CurrentOrg.switcher mount={@mount} org_id={@org_id} return_to={@return_to} compact />
      </:switcher>

      <Samen.UI.nav_group label={gettext("Settings")}>
        <Samen.UI.nav_item
          label={gettext("Automation")}
          href={path(@mount)}
          active={@active == :automation}
        >
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
              <path d="M13 2 3 14h7l-1 8 10-12h-7l1-8Z" />
            </svg>
          </:icon>
        </Samen.UI.nav_item>
        <Samen.UI.nav_item label={gettext("Runs")} href={runs_path(@mount, @org_id)} active={@active == :automation_runs}>
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M5 6h14M5 12h14M5 18h9" /></svg>
          </:icon>
        </Samen.UI.nav_item>
        <Samen.UI.nav_item label={gettext("My decisions")} href={decisions_path(@mount, @org_id)} active={@active == :automation_decisions}>
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="9" /><path d="m8 12 3 3 5-6" /></svg>
          </:icon>
        </Samen.UI.nav_item>
      </Samen.UI.nav_group>

      <:footer>
        <Samen.UI.account_footer mount={@mount} org_id={@org_id} av_style="background:#DDE2F5;color:#3B4CCA" initials="S" />
      </:footer>
    </Samen.UI.sidebar>
    """
  end
end
