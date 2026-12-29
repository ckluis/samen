defmodule Samen.Web.Work.Live do
  @moduledoc false
  # Shared Work LiveView helpers: mount assignment + the host-agnostic Work sidebar
  # (workspace branding from `mount.labels`). Same ADR-009 pattern as
  # `Samen.Web.Support.Live`.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [switcher: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount

  defdelegate assign_mount(socket, session), to: Samen.Web.Live

  @doc """
  Whether write AFFORDANCES (New task, status changes, Delete) are OFFERED on this
  mount — tenant plane only (mirrors `Samen.Web.Support.Live.writable?/1`).

  UX only, not enforcement: the kernel enforces regardless (OrgScope +
  RoleAtLeast on every write) — hiding the affordance never substitutes for the
  write-path red-path tests.
  """
  def writable?(%Mount{plane: %{kind: :operator}}), do: false
  def writable?(_), do: true

  attr :mount, Mount, required: true
  attr :org_id, :string, default: nil
  attr :active, :atom, default: nil
  attr :return_to, :string, default: nil

  def work_sidebar(assigns) do
    ~H"""
    <.sidebar
      title={CurrentOrg.name(@mount, @org_id)}
      subtitle={gettext("Work")}
      logo={Mount.label(@mount, :glyph, "W")}
      logo_style={Mount.label(@mount, :work_logo_style, "background:linear-gradient(150deg,#1D4ED8,#4338CA)")}
    >
      <:switcher>
        <.switcher mount={@mount} org_id={@org_id} return_to={@return_to} compact />
      </:switcher>
      <:search :if={surface_mounted?(mounted_surfaces(@mount), :search)}>
        <.search_box org_id={@org_id} placeholder={gettext("Search tasks, projects…")} />
      </:search>

      <.nav_group label={gettext("Work")}>
        <.nav_item label={gettext("Tasks")} href={"#{work_path(@mount)}?org=#{@org_id}"} active={@active == :work_tasks}>
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M9 12l2 2 4-4" /><circle cx="12" cy="12" r="9" /></svg>
          </:icon>
        </.nav_item>
        <.nav_item label={gettext("Projects")} href={"#{work_path(@mount)}/projects?org=#{@org_id}"} active={@active == :work_projects}>
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M3 9h18" /></svg>
          </:icon>
        </.nav_item>
        <.nav_item label={gettext("Timeline")} href={"#{work_path(@mount)}/timeline?org=#{@org_id}"} active={@active == :work_timeline}>
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M3 6h13M3 12h9M3 18h15" /></svg>
          </:icon>
        </.nav_item>
        <.nav_item label={gettext("Tree")} href={"#{work_path(@mount)}/tree?org=#{@org_id}"} active={@active == :work_tree}>
          <:icon>
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M5 4v6a2 2 0 002 2h4M5 12v4a2 2 0 002 2h4" /><rect x="11" y="3" width="8" height="4" rx="1" /><rect x="11" y="10" width="8" height="4" rx="1" /><rect x="11" y="16" width="8" height="4" rx="1" /></svg>
          </:icon>
        </.nav_item>
      </.nav_group>

      <:footer>
        <.account_footer mount={@mount} org_id={@org_id} av_style="background:#DBEAFE;color:#1E3A8A" initials="W" />
      </:footer>
    </.sidebar>
    """
  end

  @doc "The Work mount path prefix, honoring a host label override (default `/work`)."
  def work_path(mount), do: Mount.label(mount, :work_path, "/work")
end
