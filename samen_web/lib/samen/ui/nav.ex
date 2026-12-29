defmodule Samen.UI.Nav do
  @moduledoc """
  Navigation primitives of the `Samen.UI` kit: `sidebar/1`, `nav_group/1`,
  `nav_item/1`, the inherited `module_nav/1`, `topbar/1`, and the `tabs/1` + `tab/1`
  bar. Split out of the `Samen.UI` god-module (behaviour-identical); `module_nav/1`
  composes `nav_group/1`/`nav_item/1` as SIBLINGS in this same module. `Samen.UI`
  re-exports each via `defdelegate`.
  """
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Web.Mount
  alias Samen.Web.SuiteGate

  # ---------------------------------------------------------------------------
  # Sidebar
  # ---------------------------------------------------------------------------

  @doc """
  The sidebar container. `title` / `subtitle` render the workspace header next to a
  square logo (`logo` = the single glyph, default "S"; `logo_style` optionally
  restyles the gradient). The default inner block holds `nav_group/1`s. Optional
  `:search` and `:footer` slots render the search box and the user footer.
  """
  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :logo, :string, default: "S"
  attr :logo_style, :string, default: nil
  slot :switcher
  slot :search
  slot :footer
  slot :inner_block, required: true

  def sidebar(assigns) do
    ~H"""
    <aside class="side" id="samen-nav">
      <div class="ws">
        <div class="logo" style={@logo_style}>{@logo}</div>
        <div class="who">
          <b>{@title}</b>
          <span :if={@subtitle}>{@subtitle}</span>
        </div>
        <%= if @switcher != [] do %>
          {render_slot(@switcher)}
        <% else %>
          <div class="col">⌄</div>
        <% end %>
      </div>
      {render_slot(@search)}
      {render_slot(@inner_block)}
      {render_slot(@footer)}
    </aside>
    """
  end

  @doc """
  A labelled nav group: a `.grp` uppercase label followed by its `nav_item/1`s.
  """
  attr :label, :string, required: true
  slot :inner_block, required: true

  def nav_group(assigns) do
    ~H"""
    <div class="grp">{@label}</div>
    <nav class="nav">
      {render_slot(@inner_block)}
    </nav>
    """
  end

  @doc """
  A single sidebar nav item. `label` is the link text, `href` the target,
  `active` toggles the selected `.on` state. Provide an optional `:icon` slot for
  the leading glyph. `count` renders a right-aligned monospace count; `dot: true`
  renders a status dot instead (they are mutually exclusive — `count` wins).
  """
  attr :label, :string, required: true
  attr :href, :string, default: "#"
  attr :active, :boolean, default: false
  attr :count, :any, default: nil
  attr :dot, :boolean, default: false
  slot :icon

  def nav_item(assigns) do
    ~H"""
    <a href={@href} class={@active && "on"}>
      <span :if={@icon != []} class="i">{render_slot(@icon)}</span>
      {@label}
      <span :if={@count != nil} class="cnt">{@count}</span>
      <span :if={@count == nil and @dot} class="dot"></span>
    </a>
    """
  end

  @doc """
  The INHERITED module navigation — the framework single source of truth for the
  CRM/Billing/Support nav groups that EVERY vertical shows (the "inherited 80%").

  This is the ADR-009 split of the old driftwood-local `module_nav/1`: the freight
  "Operations" group was vertical-specific and moves OUT (a host passes its own 20% nav
  through the `:extra` slot); the CRM/Billing/Support groups are framework-level and stay
  here, parameterized so any host mounts them.

  Attrs:

    * `org_id`   — threaded into every href so navigation preserves the `?org=` selector.
    * `active`   — one of `:crm_companies | :crm_contacts | :crm_pipeline | :crm_calendar |
      :crm_dashboard | :crm_mailbox | :crm_sequences | :billing_overview | :billing_invoices |
      :billing_dunning | :billing_usage | :billing_plans | :support_tickets | :settings | :automation` (or `nil`).
    * `crm_path` / `billing_path` / `support_path` — the mount path prefix per module
      (default `/crm`, `/billing`, `/support`). A host that mounted CRM at `/customers`
      passes `crm_path: "/customers"`.
    * `settings_path` / `automation_path` — the mount path prefix for the Settings (PP-8) /
      Automation (PP-9) surfaces (default `/settings`, `/automation`) — both real shipped
      framework surfaces that otherwise have NO nav entry anywhere (they were total nav
      islands, hand-typed-URL-only).

  The `:extra` slot renders BEFORE the inherited groups — a host puts its vertical-specific
  nav groups (e.g. freight "Operations") there. The inherited nav is the framework's; the
  20% nav is the vertical's. See `host_nav_extra/1` for a DATA-driven way to populate this
  slot identically from every framework sidebar (PP-10).
  """
  attr :org_id, :string, default: nil
  attr :active, :atom, default: nil
  attr :mount, :any,
    default: nil,
    doc: """
    The page's mount. With it, the groups and the paths come from the page's router (`Samen.UI.Routes`): only the surfaces
    it mounts are rendered, each linked at its route's real path, and a mount with no router renders no groups. An explicit
    `surfaces` or `*_path` still wins.
    """

  attr :crm_path, :string, default: nil
  attr :billing_path, :string, default: nil
  attr :support_path, :string, default: nil
  attr :marketing_path, :string, default: nil
  attr :notifications_path, :string, default: nil
  attr :settings_path, :string, default: nil
  attr :automation_path, :string, default: nil

  attr :notifications_unread, :any,
    default: nil,
    doc: "unread count feeding the nav_item badge (nil → unlit; AC-G2-7)"

  attr :surfaces, :any,
    default: :all,
    doc: """
    Which inherited nav GROUPS this host actually mounts — the X1 dead-link guard (ADR-045
    §4.1). `:all` (default) renders every group, correct for a full vertical that mounts them
    all (driftwood/pawchart) and for every pre-existing caller. A LIST of surface atoms
    (`:inbox | :crm | :billing | :support | :marketing | :settings | :automation`) renders
    ONLY those groups, so a host that mounts a SUBSET — a generated
    `mix samen.gen.app --modules …` app whose router mounts billing + notifications (+ the
    selected `--modules`) but never CRM/Support/Marketing/Automation — never emits a nav link
    to a route it never mounted (clicking one otherwise raises `Phoenix.Router.NoRouteError`).
    Filtered by construction here so the nav is correct for ANY `--modules` subset without a
    per-app fork.
    """

  slot :extra

  def module_nav(assigns) do
    assigns = resolve_nav(assigns)

    ~H"""
    {render_slot(@extra)}

    <.nav_group :if={surface_mounted?(@surfaces, :inbox)} label={gettext("Inbox")}>
      <.nav_item
        label={gettext("Notifications")}
        href={"#{@notifications_path}?org=#{@org_id}"}
        active={@active == :notifications}
        count={@notifications_unread}
      >
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M18 8a6 6 0 1 0-12 0c0 7-3 9-3 9h18s-3-2-3-9" /><path d="M13.7 21a2 2 0 0 1-3.4 0" /></svg>
        </:icon>
      </.nav_item>
    </.nav_group>

    <.nav_group :if={shown?(@surfaces, :crm)} label={gettext("CRM")}>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.CompaniesLive)} label={gettext("Companies")} href={"#{@crm_path}/companies?org=#{@org_id}"} active={@active == :crm_companies}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M3 9h18" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.ContactsLive)} label={gettext("Contacts")} href={"#{@crm_path}/contacts?org=#{@org_id}"} active={@active == :crm_contacts}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="8" r="3.2" /><path d="M5 20c0-3.5 3-6 7-6s7 2.5 7 6" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.PipelineLive)} label={gettext("Pipeline")} href={"#{@crm_path}/pipeline?org=#{@org_id}"} active={@active == :crm_pipeline}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M5 3v18M12 6v15M19 9v12" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.CalendarLive)} label={gettext("Calendar")} href={"#{@crm_path}/calendar?org=#{@org_id}"} active={@active == :crm_calendar}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="17" rx="2" /><path d="M3 9h18M8 2v4M16 2v4" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.DashboardLive)} label={gettext("Dashboard")} href={"#{@crm_path}/dashboard?org=#{@org_id}"} active={@active == :crm_dashboard}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M4 19V10M12 19V5M20 19v-7" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.MailboxLive)} label={gettext("Mailbox")} href={"#{@crm_path}/mailbox?org=#{@org_id}"} active={@active == :crm_mailbox}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="5" width="18" height="14" rx="2" /><path d="M3 7l9 6 9-6" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.CRM.SequencesLive)} label={gettext("Sequences")} href={"#{@crm_path}/sequences?org=#{@org_id}"} active={@active == :crm_sequences}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M4 6h13M4 12h13M4 18h9" /><circle cx="20" cy="6" r="1.6" /><circle cx="20" cy="12" r="1.6" /></svg>
        </:icon>
      </.nav_item>
    </.nav_group>

    <.nav_group :if={shown?(@surfaces, :billing)} label={gettext("Billing")}>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Billing.OverviewLive)} label={gettext("Customers")} href={"#{@billing_path}?org=#{@org_id}"} active={@active == :billing_overview}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M12 2v20M17 5H9.5a3.5 3.5 0 0 0 0 7h5a3.5 3.5 0 0 1 0 7H6" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Billing.InvoicesLive)} label={gettext("Invoices")} href={"#{@billing_path}/invoices?org=#{@org_id}"} active={@active == :billing_invoices}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M6 2h9l5 5v15H6z" /><path d="M9 12h7M9 16h7M9 8h3" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Billing.DunningLive)} label={gettext("Dunning")} href={"#{@billing_path}/dunning?org=#{@org_id}"} active={@active == :billing_dunning}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="9" /><path d="M12 7v5l3 2" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Billing.UsageLive)} label={gettext("Usage")} href={"#{@billing_path}/usage?org=#{@org_id}"} active={@active == :billing_usage}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M4 20V10M10 20V4M16 20v-7M22 20H2" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Billing.PlansLive)} label={gettext("Plans")} href={"#{@billing_path}/plans?org=#{@org_id}"} active={@active == :billing_plans}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="5" width="18" height="14" rx="2" /><path d="M3 10h18" /></svg>
        </:icon>
      </.nav_item>
    </.nav_group>

    <.nav_group :if={shown?(@surfaces, :support)} label={gettext("Support")}>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Support.TicketsLive)} label={gettext("Tickets")} href={"#{@support_path}?org=#{@org_id}"} active={@active == :support_tickets}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Support.KbLive)} label={gettext("Knowledge base")} href={"#{@support_path}/kb?org=#{@org_id}"} active={@active == :support_kb}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M4 19.5A2.5 2.5 0 0 1 6.5 17H20" /><path d="M6.5 2H20v20H6.5A2.5 2.5 0 0 1 4 19.5v-15A2.5 2.5 0 0 1 6.5 2z" /></svg>
        </:icon>
      </.nav_item>
    </.nav_group>

    <.nav_group :if={shown?(@surfaces, :marketing)} label={gettext("Marketing")}>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Marketing.CampaignsLive)} label={gettext("Campaigns")} href={"#{@marketing_path}/campaigns?org=#{@org_id}"} active={@active == :marketing_campaigns}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M3 11l18-8-8 18-2-8-8-2z" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Marketing.SegmentsLive)} label={gettext("Segments")} href={"#{@marketing_path}/segments?org=#{@org_id}"} active={@active == :marketing_segments}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="8" cy="8" r="4" /><path d="M14 20a6 6 0 0 0-12 0" /><path d="M15 7h6M18 4v6" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item :if={SuiteGate.on?(Samen.Web.Marketing.LeadsLive)} label={gettext("Leads")} href={"#{@marketing_path}/leads?org=#{@org_id}"} active={@active == :marketing_leads}>
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M3 17l6-6 4 4 8-8" /><path d="M17 7h4v4" /></svg>
        </:icon>
      </.nav_item>
    </.nav_group>

    <.nav_group
      :if={surface_mounted?(@surfaces, :settings) or shown?(@surfaces, :automation)}
      label={gettext("Workspace")}
    >
      <.nav_item
        :if={surface_mounted?(@surfaces, :settings)}
        label={gettext("Settings")}
        href={"#{@settings_path}?org=#{@org_id}"}
        active={@active == :settings}
      >
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="3" /><path d="M19.4 15a1.7 1.7 0 0 0 .34 1.87l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.7 1.7 0 0 0-1.87-.34 1.7 1.7 0 0 0-1 1.55V21a2 2 0 1 1-4 0v-.09A1.7 1.7 0 0 0 9 19.4a1.7 1.7 0 0 0-1.87.34l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06A1.7 1.7 0 0 0 4.6 15a1.7 1.7 0 0 0-1.55-1H3a2 2 0 1 1 0-4h.09A1.7 1.7 0 0 0 4.6 9a1.7 1.7 0 0 0-.34-1.87l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06A1.7 1.7 0 0 0 9 4.6a1.7 1.7 0 0 0 1-1.55V3a2 2 0 1 1 4 0v.09a1.7 1.7 0 0 0 1 1.55 1.7 1.7 0 0 0 1.87-.34l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06A1.7 1.7 0 0 0 19.4 9a1.7 1.7 0 0 0 1.55 1H21a2 2 0 1 1 0 4h-.09a1.7 1.7 0 0 0-1.55 1z" /></svg>
        </:icon>
      </.nav_item>
      <.nav_item
        :if={shown?(@surfaces, :automation)}
        label={gettext("Automation")}
        href={"#{@automation_path}?org=#{@org_id}"}
        active={@active == :automation}
      >
        <:icon>
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M13 2 3 14h7l-1 8 10-12h-7l1-8Z" /></svg>
        </:icon>
      </.nav_item>
    </.nav_group>
    """
  end

  # X1 (ADR-045 §4.1) — the dead-link guard. A nav GROUP/item renders ONLY when the host
  # actually mounts its surface, so a `mix samen.gen.app --modules …` subset app never emits a
  # link to a route it never mounted (clicking one otherwise raises
  # `Phoenix.Router.NoRouteError`). `:all` (the default, a full vertical mounting every group,
  # and every pre-existing caller) renders everything unchanged; a LIST renders only its
  # members. Correct for ANY subset with no per-app fork.
  # Fill the paths and the surface list from the page's router when a mount was given; the old defaults otherwise.
  defp resolve_nav(assigns) do
    table = assigns.mount && table(assigns.mount)
    from = fn key, strip, default -> (table && Samen.UI.Routes.path(table, key) |> strip_suffix(strip)) || default end

    surfaces =
      cond do
        assigns.surfaces != :all -> assigns.surfaces
        assigns.mount == nil -> :all
        true -> mounted_surfaces(assigns.mount)
      end

    assigns
    |> assign(:surfaces, surfaces)
    |> assign(:crm_path, assigns.crm_path || from.(:crm, "/companies", "/crm"))
    |> assign(:billing_path, assigns.billing_path || from.(:billing, "", "/billing"))
    |> assign(:support_path, assigns.support_path || from.(:support, "", "/support"))
    |> assign(:marketing_path, assigns.marketing_path || from.(:marketing, "/campaigns", "/marketing"))
    |> assign(:notifications_path, assigns.notifications_path || from.(:inbox, "", "/notifications"))
    |> assign(:settings_path, assigns.settings_path || from.(:settings, "", "/settings"))
    |> assign(:automation_path, assigns.automation_path || from.(:automation, "", "/automation"))
  end

  # A group stands while it is mounted and one of its pages is there (`Samen.Web.SuiteGate`); each item asks for its own page. The CRM
  # group has pages of three suites.
  @groups %{
    crm: [Samen.Web.CRM.CompaniesLive, Samen.Web.CRM.MailboxLive, Samen.Web.CRM.SequencesLive],
    billing: [Samen.Web.Billing.OverviewLive],
    support: [Samen.Web.Support.TicketsLive, Samen.Web.Support.KbLive],
    marketing: [Samen.Web.Marketing.CampaignsLive],
    automation: [Samen.Web.Automation.BuilderLive]
  }

  defp shown?(surfaces, group), do: surface_mounted?(surfaces, group) and Enum.any?(@groups[group], &SuiteGate.on?/1)

  defp strip_suffix(nil, _), do: nil
  defp strip_suffix(path, suffix), do: String.replace_suffix(path, suffix, "")

  @doc """
  Whether `surface` is mounted, given `surfaces` (`:all` or a list of surface atoms): the one test the nav groups and
  a sidebar's search box ask. A sidebar passes `mounted_surfaces/1` of its mount.
  """
  @spec surface_mounted?(:all | [atom()], atom()) :: boolean()
  def surface_mounted?(:all, _surface), do: true
  def surface_mounted?(surfaces, surface) when is_list(surfaces), do: surface in surfaces

  @router_label :__router__

  @doc "The label key under which `Samen.Web.Live.assign_mount/2` stashes the page's router onto the mount (runtime only)."
  def router_label, do: @router_label

  # The route table of the page a mount belongs to (`Samen.UI.Routes`), or nil when the page has no router.
  defp table(%Mount{} = mount), do: mount |> Mount.label(@router_label, nil) |> Samen.UI.Routes.for()
  defp table(router) when is_atom(router), do: Samen.UI.Routes.for(router)
  defp table(_), do: nil

  @doc """
  The navigation groups the page's router mounts, as the list `module_nav/1` takes. Takes a mount (whose router
  `Samen.Web.Live.assign_mount/2` stashed) or a router module. A render with NO router answers `[]` (see
  `Samen.UI.Routes`): no groups, and no search box.
  """
  @spec mounted_surfaces(Mount.t() | module() | nil) :: [atom()]
  def mounted_surfaces(mount_or_router) do
    case table(mount_or_router) do
      %{surfaces: surfaces} -> for %{key: key, nav?: true} <- surfaces, do: key
      nil -> []
    end
  end

  @doc """
  The links to every framework surface the page's router mounts, `[{label, href}]`, each at the path its route really has
  and carrying the organisation: what the home page lists so a person can reach the product. Empty for a render with no router.
  The pages of a suite that is off are left out (`Samen.Suites`).
  """
  @spec surface_links(Mount.t() | module() | nil, String.t() | nil) :: [{String.t(), String.t()}]
  def surface_links(mount_or_router, org_id) do
    case table(mount_or_router) do
      %{} = table ->
        query = if is_binary(org_id), do: "?org=" <> URI.encode_www_form(org_id), else: ""
        for %{label: label, path: path} <- Samen.UI.Routes.shown(table), do: {label, path <> query}

      nil ->
        []
    end
  end

  # ---------------------------------------------------------------------------
  # Account footer — who is signed in, and the way out
  # ---------------------------------------------------------------------------

  @doc """
  The path the sign-out form posts to: the route of the page's router that `samen_auth_routes/1` declares for
  `Samen.Web.Auth.SessionController.delete/2`, or `nil` when the router has none or the page has no router (then there is
  no form).
  """
  @spec logout_path(Mount.t() | module() | nil) :: String.t() | nil
  def logout_path(mount_or_router) do
    case table(mount_or_router) do
      %{logout: path} -> path
      nil -> nil
    end
  end

  @doc "Whether an authenticated principal is behind the page (the one `Samen.Web.Live.assign_mount/2` stashed on the mount)."
  @spec account_signed_in?(Mount.t() | nil) :: boolean()
  def account_signed_in?(%Mount{} = mount), do: is_binary(Mount.label(mount, Samen.Web.TenantRole.principal_label(), nil))
  def account_signed_in?(_), do: false

  @doc """
  The Sign out button: a `POST` form carrying the CSRF token (`POST /logout` revokes the current session; a `GET` of the
  same path changes nothing, so this is never a link). Rendered by `account_footer/1` on the module sidebars, and by the
  pages that have no sidebar (the home page, the setup wizard).
  """
  attr :mount, :any, default: nil
  attr :id, :string, default: "sign-out-form"

  def sign_out_form(assigns) do
    assigns = assign(assigns, :action, logout_path(assigns.mount))

    ~H"""
    <form :if={account_signed_in?(@mount) and @action} id={@id} class="sign-out" method="post" action={@action} style="margin:0">
      <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
      <button type="submit" class="btn" style="width:100%">{gettext("Sign out")}</button>
    </form>
    """
  end

  @doc """
  The footer of every sidebar of a signed-in page of the framework (the module sidebars, settings, search, csv import,
  the AI, chat and analytics pages) and of a generated app's `/menu`: who is signed in (name, role, organisation) and
  the Sign out button (`sign_out_form/1`). It replaces the static user chip. The operator console's sidebar renders it for a person signed in through the framework session
  (`Samen.Web.Operator.Live`).

  It reads nothing. The account is resolved ONCE per page mount and per change of organisation or person, by the hook
  `Samen.Web.Live.assign_mount/2` attaches, and carried on the mount (`:__account__`); a re-render that changes neither
  reuses it. The role shown is the one read when the page opened: a membership change elsewhere shows at the next page
  load. A footer rendered for another organisation than the one resolved, or with nothing resolved, says only
  "Signed in" (it never shows another organisation's name), and a failed read leaves the same.

    * `av_style` - the avatar's colours (each module keeps its own).
  """
  attr :mount, :any, required: true
  attr :org_id, :string, default: nil
  attr :av_style, :string, default: "background:#EDE9FE;color:#5B21B6"
  attr :initials, :string, default: "S"

  def account_footer(assigns) do
    assigns = assign(assigns, :account, resolved_account(assigns.mount, assigns.org_id))

    ~H"""
    <div class="foot" id="account-footer" style="flex-wrap:wrap">
      <div class="av" style={@av_style}>{@account.initials || @initials}</div>
      <div class="m">
        <b id="account-name">{@account.name}</b>
        <span :if={@account.role} id="account-role">{Samen.UI.Names.name(@account.role)}</span>
        <span :if={@account.org} id="account-org">{@account.org}</span>
      </div>
      <.sign_out_form mount={@mount} />
    </div>
    """
  end

  @account_label :__account__

  @doc false
  def account_label, do: @account_label

  # The account the hook resolved, when it is for THIS organisation; otherwise nothing is known and nothing is read.
  defp resolved_account(%Mount{} = mount, org_id) do
    case Mount.label(mount, @account_label, nil) do
      {^org_id, account} -> account
      _ -> if account_signed_in?(mount), do: unknown_account(), else: chip_account(mount)
    end
  end

  defp resolved_account(_, _), do: unknown_account()

  defp unknown_account, do: %{signed_in?: true, name: gettext("Signed in"), role: nil, org: nil, initials: nil}

  @doc false
  # The footer's facts. `signed_in?` is whether a principal is behind the page; the rest are display values (a name
  # may be a `%Samen.Masked{}`, which renders `••••`). A failed read leaves the name and organisation out: the footer
  # says "Signed in" and the page is untouched.
  def account(%Mount{} = mount, org_id) do
    if account_signed_in?(mount),
      do: signed_in_account(mount, org_id, Mount.label(mount, Samen.Web.TenantRole.principal_label(), nil)),
      else: chip_account(mount)
  end

  def account(_no_mount, _org_id),
    do: %{signed_in?: false, name: gettext("Signed in"), role: nil, org: nil, initials: nil}

  defp chip_account(mount) do
    %{
      signed_in?: false,
      name: Mount.label(mount, :user_name, gettext("Signed in")),
      role: Mount.label(mount, :user_role, "member"),
      org: nil,
      initials: Mount.label(mount, :user_initials, nil)
    }
  end

  defp signed_in_account(mount, org_id, principal) do
    # a mount whose namespace has no people (the operator's desk chat) and that names none (`:identity_namespace`) knows no name
    actor = if is_binary(org_id) and people?(mount), do: Samen.Web.CurrentOrg.resolve_actor(mount, principal, org_id)

    {name, org} =
      if actor do
        idmount = Samen.Web.CurrentOrg.identity_mount(mount)
        scope = Samen.Web.TenantActor.user_scope(mount, org_id, actor.id, actor.role)
        {person_name(idmount, scope, actor.id), org_name(idmount, scope, org_id)}
      else
        {nil, nil}
      end

    %{signed_in?: true, name: name || gettext("Signed in"), role: actor && actor.role, org: org, initials: initials(name)}
  end

  defp people?(mount), do: Ash.Resource.Info.resource?(Mount.resource(Samen.Web.CurrentOrg.identity_mount(mount), User))

  # The person's own name, as the settings read layer resolves it on the plane of the acting scope.
  defp person_name(idmount, scope, user_id) do
    case Samen.Web.Settings.Reads.get_user_result(idmount, scope, user_id) do
      {:ok, user} -> Samen.Web.Settings.Profile.display_name(user)
      _ -> nil
    end
  end

  # The organisation's name from the Identity `Org` row (the read the home page makes), not from the host's org
  # directory: a module mount of a generated app has none.
  defp org_name(idmount, scope, org_id) do
    case Samen.Web.Onboarding.org_result(idmount, scope, org_id) do
      {:ok, %{name: name}} when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  defp initials(name) when is_binary(name) do
    case name |> String.split(~r/\s+/, trim: true) |> Enum.map(&String.first/1) |> Enum.take(2) do
      [] -> nil
      letters -> letters |> Enum.join() |> String.upcase()
    end
  end

  defp initials(_masked_or_none), do: nil

  # ---------------------------------------------------------------------------
  # Host nav extra (PP-10) — data-driven vertical nav, rendered identically from
  # every framework sidebar
  # ---------------------------------------------------------------------------

  @doc """
  PP-10 (Batch 3 NAV-REACHABILITY) — renders a HOST's own vertical-specific nav group
  (e.g. driftwood's freight "Operations") from DATA, so it appears consistently on every
  framework-mounted tenant sidebar, not only the host's own bespoke page (`BrokerLive`
  previously rendered "Operations" itself via `module_nav`'s `:extra` slot, but nothing
  else did — the group vanished the instant a tenant left `/broker`).

  A host opts in via the `:host_nav_extra` mount label — `{mod, fun, args}`, called as
  `apply(mod, fun, args ++ [org_id])` — the SAME "host supplies DATA, framework renders
  it" pattern as `:object_cards` (`Samen.Web.ObjectRef.Registry`) / `:aggregate_loader`
  (ADR-009): a session-safe MFA, never a closure. Expected return shape:

      %{label: "Operations", items: [%{label: "Dispatch board", href: "/broker?org=..."}]}

  Absent the label, an erroring resolver, or a malformed return → renders nothing
  (fail-safe, mirrors `ObjectRef.Registry.card_for/4`'s rescue-to-default posture — a host
  nav bug never breaks the inherited sidebar). Place inside `module_nav/1`'s `:extra` slot:

      <.module_nav org_id={@org_id} active={@active}>
        <:extra><.host_nav_extra mount={@mount} org_id={@org_id} /></:extra>
      </.module_nav>
  """
  attr :mount, Mount, required: true
  attr :org_id, :string, default: nil

  def host_nav_extra(assigns) do
    assigns = assign(assigns, :group, host_nav_extra_data(assigns.mount, assigns.org_id))

    ~H"""
    <.nav_group :if={@group} label={@group.label}>
      <.nav_item :for={item <- @group.items} label={item.label} href={item.href} />
    </.nav_group>
    """
  end

  defp host_nav_extra_data(mount, org_id) do
    case Mount.label(mount, :host_nav_extra, nil) do
      {mod, fun, args} when is_atom(mod) and is_atom(fun) and is_list(args) ->
        case apply(mod, fun, args ++ [org_id]) do
          %{label: label, items: items} = group when is_binary(label) and is_list(items) ->
            %{group | items: Enum.filter(items, &nav_item_shape?/1)}

          _ ->
            nil
        end

      _ ->
        nil
    end
  rescue
    # A raising host resolver omits the extra group (navigation chrome must not take the sidebar down)
    # but is reported by name and exception module, so a broken resolver is visible in the logs.
    e ->
      Samen.Web.Reads.Guard.report(:host_nav_extra, nil, e)
      nil
  end

  # An item the sidebar can render: a map with a binary `:label` and `:href`. Anything else
  # (missing key, non-map, nil href) is dropped here instead of raising a KeyError in the
  # template — outside this module's `rescue` — and taking the whole sidebar down (F22).
  defp nav_item_shape?(%{label: label, href: href}) when is_binary(label) and is_binary(href), do: true
  defp nav_item_shape?(_), do: false

  # ---------------------------------------------------------------------------
  # Topbar (breadcrumb + title + actions)
  # ---------------------------------------------------------------------------

  @doc """
  The main-pane topbar: a breadcrumb trail (`crumbs` = a list of strings, joined
  with `/`), the page `title` (an `<h1>`), and an optional `:actions` slot for
  buttons on the right.
  """
  attr :title, :string, required: true
  attr :crumbs, :list, default: []
  slot :actions

  def topbar(assigns) do
    ~H"""
    <div class="top">
      <div :if={@crumbs != []} class="crumb">
        <%= for {crumb, idx} <- Enum.with_index(@crumbs) do %>
          <span :if={idx > 0} class="sep">/</span>
          {crumb}
        <% end %>
      </div>
      <div class="head">
        <h1>{@title}</h1>
        <div :if={@actions != []} class="actions">
          {render_slot(@actions)}
        </div>
      </div>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Tabs
  # ---------------------------------------------------------------------------

  @doc "The tab bar container. Holds `tab/1`s in its inner block."
  slot :inner_block, required: true

  def tabs(assigns) do
    ~H"""
    <div class="tabs">
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc "One tab. `active` toggles the selected underline. Optional `:icon` slot."
  attr :label, :string, required: true
  attr :href, :string, default: "#"
  attr :active, :boolean, default: false
  slot :icon

  def tab(assigns) do
    ~H"""
    <a href={@href} class={@active && "on"}>
      <span :if={@icon != []} class="i">{render_slot(@icon)}</span>
      {@label}
    </a>
    """
  end
end
