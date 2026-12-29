defmodule Samen.Web.Settings.Live do
  @moduledoc false
  # Shared chrome for the framework SETTINGS LiveViews (WS-E E5; ADR-029) — the sidebar
  # nav across the three settings sub-surfaces (Profile · API keys · Security) and the
  # small plane helpers each surface reads. Mirrors `Samen.Web.Files.Live`.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI, only: [sidebar: 1, account_footer: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount

  @doc "Is this mount rendering on the operator (impersonation) plane?"
  def operator_plane?(%Mount{plane: %{kind: :operator}}), do: true
  def operator_plane?(_), do: false

  attr :id, :string, required: true
  attr :path, :string, default: nil

  @doc "A record named by its id: a link to the organisation's record screen when `path` is given, else the id as text."
  def record_ref(assigns) do
    ~H|<a :if={@path} href={@path}>{@id}</a><span :if={!@path}>{@id}</span>|
  end

  attr :mount, Mount, default: nil
  attr :org_id, :string, default: nil
  attr :active, :atom, default: :profile
  attr :user_id, :string, default: nil

  @doc "The settings sidebar with the three sub-surface nav links."
  def settings_sidebar(assigns) do
    ~H"""
    <.sidebar
      title={CurrentOrg.name(@mount, @org_id)}
      subtitle={gettext("Settings")}
      logo={Mount.label(@mount, :glyph, "S")}
    >
      <nav class="module-nav" aria-label={gettext("Settings")}>
        <a href={href("/settings", @org_id, @user_id)} class={nav_class(@active, :profile)} id="settings-nav-profile">
          {gettext("Profile")}
        </a>
        <a href={href("/settings/api-keys", @org_id, @user_id)} class={nav_class(@active, :api_keys)} id="settings-nav-api-keys">
          {gettext("API keys")}
        </a>
        <a href={href("/settings/security", @org_id, @user_id)} class={nav_class(@active, :security)} id="settings-nav-security">
          {gettext("Security")}
        </a>
        <a href={href("/settings/members", @org_id, @user_id)} class={nav_class(@active, :members)} id="settings-nav-members">
          {gettext("Members")}
        </a>
        <a
          href={href("/settings/invitations", @org_id, @user_id)}
          class={nav_class(@active, :invitations)}
          id="settings-nav-invitations"
        >
          {gettext("Invitations")}
        </a>
        <a href={href("/settings/privacy", @org_id, @user_id)} class={nav_class(@active, :privacy)} id="settings-nav-privacy">
          {gettext("Personal data")}
        </a>
        <a
          href={href("/settings/reveal-approvals", @org_id, @user_id)}
          class={nav_class(@active, :reveal_approvals)}
          id="settings-nav-reveal-approvals"
        >
          {gettext("Reveal approvals")}
        </a>
        <a href={href("/settings/replays", @org_id, @user_id)} class={nav_class(@active, :replays)} id="settings-nav-replays">
          {gettext("Session replays")}
        </a>
        <a :if={Samen.Web.Feedback.on?()} href={href("/settings/feedback", @org_id, @user_id)} class={nav_class(@active, :feedback)} id="settings-nav-feedback">{Samen.Web.Feedback.link_text()}</a>
      </nav>

      <:footer>
        <.account_footer mount={@mount} org_id={@org_id} initials="S" />
      </:footer>
    </.sidebar>
    """
  end

  defp nav_class(active, active), do: "module-nav-item on"
  defp nav_class(_active, _item), do: "module-nav-item"

  defp href(path, org_id, user_id) do
    query =
      [org: org_id, user: user_id]
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> URI.encode_query()

    if query == "", do: path, else: "#{path}?#{query}"
  end
end
