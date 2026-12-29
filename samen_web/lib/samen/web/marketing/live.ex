defmodule Samen.Web.Marketing.Live do
  @moduledoc """
  Shared Marketing LiveView helpers (ADR-011 §7): mount assignment (re-exported from
  `Samen.Web.Live`) and the Marketing sidebar. Mirrors `Samen.Web.CRM.Live` — the sidebar is
  HOST-AGNOSTIC (workspace title / glyph from `mount.labels`), and the Marketing nav group is
  the framework single source of truth (`Samen.UI.module_nav/1`), so every vertical inherits
  the campaigns / segments / leads nav identically.
  """
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [switcher: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount

  @doc "Read the mount out of the session (see `Samen.Web.Live.assign_mount/2`)."
  defdelegate assign_mount(socket, session), to: Samen.Web.Live

  @doc """
  Whether the Marketing surfaces should OFFER write affordances (A3 CRUD wiring —
  mirrors `Samen.Web.CRM.Live.writable?/1`): tenant plane yes, operator/impersonation
  plane no (the operator's Marketing lens is read-only posture).

  This is UX, not enforcement: the kernel enforces regardless (OrgScope + role gates on
  every write; `Samen.Pii.WriteGuard` rejects an operator-plane plaintext write to any
  vaulted attribute — e.g. `Subscriber.email` — at the Ash write path, MC-1 /
  Invariant L1). Hiding the affordance never substitutes for the write-path red paths.
  """
  def writable?(%Mount{plane: %{kind: :operator}}), do: false
  def writable?(_), do: true

  attr :mount, Mount, required: true
  attr :org_id, :string, default: nil
  attr :active, :atom, default: nil
  attr :return_to, :string, default: nil

  @doc "The Marketing sidebar — resolved current-org header + switcher + the inherited `module_nav`."
  def marketing_sidebar(assigns) do
    ~H"""
    <.sidebar
      title={CurrentOrg.name(@mount, @org_id)}
      subtitle={gettext("Marketing")}
      logo={Mount.label(@mount, :glyph, "S")}
      logo_style={Mount.label(@mount, :crm_logo_style, "background:linear-gradient(150deg,#0E7C5A,#17A06E)")}
    >
      <:switcher>
        <.switcher mount={@mount} org_id={@org_id} return_to={@return_to} compact />
      </:switcher>
      <:search :if={surface_mounted?(mounted_surfaces(@mount), :search)}>
        <.search_box org_id={@org_id} placeholder={gettext("Search campaigns, segments…")} />
      </:search>

      <.module_nav mount={@mount} org_id={@org_id} active={@active}>
        <:extra><.host_nav_extra mount={@mount} org_id={@org_id} /></:extra>
      </.module_nav>

      <:footer>
        <.account_footer mount={@mount} org_id={@org_id} av_style="background:#D6E9DF;color:#1E7A45" initials="S" />
      </:footer>
    </.sidebar>
    """
  end

  @doc "The Marketing plane note copy (tenant = clear / operator = masked), reused across pages."
  def marketing_plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  def marketing_plane_note(_), do: gettext("your org in the clear")

  @doc "The mount's Marketing path prefix (labels-driven, default `/marketing`)."
  def marketing_path(mount), do: Mount.label(mount, :marketing_path, "/marketing")
end
