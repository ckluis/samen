defmodule Samen.Web.UIKitLive do
  @moduledoc """
  The `/ui-kit` living catalog — a single page that renders every `Samen.UI` component so a
  host (or a designer) can eyeball the kit against the CSS. Host-agnostic; no data reads.
  Promoted from driftwood-local `DriftwoodWeb.UIKitLive` (ADR-009 §7.1).
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="ui-kit">
      <.app_shell>
        <:sidebar>
          <.sidebar title={gettext("Samen.UI")} subtitle={gettext("Component catalog")} logo="S">
            <.nav_group label={gettext("Kit")}>
              <.nav_item label={gettext("Buttons")} href="#buttons" active />
              <.nav_item label={gettext("Pills")} href="#pills" />
              <.nav_item label={gettext("Metrics")} href="#metrics" />
              <.nav_item label={gettext("Table")} href="#table" />
              <.nav_item label={gettext("Progress")} href="#progress" />
              <.nav_item label={gettext("Banners")} href="#banners" />
            </.nav_group>
          </.sidebar>
        </:sidebar>

        <.topbar title={gettext("Samen.UI catalog")} crumbs={[gettext("Framework"), gettext("UI"), gettext("Catalog")]} />

        <div class="wrap">
          <div class="gtitle" id="buttons"><h3>{gettext("Buttons")}</h3></div>
          <div class="card" style="padding:18px;display:flex;gap:10px">
            <.button>{gettext("Default")}</.button>
            <.button variant="primary">{gettext("Primary")}</.button>
          </div>

          <div class="gtitle" id="pills"><h3>{gettext("Pills")}</h3></div>
          <div class="card" style="padding:18px;display:flex;gap:8px;flex-wrap:wrap">
            <.pill variant="ok">{gettext("ok")}</.pill>
            <.pill variant="warn">{gettext("warn")}</.pill>
            <.pill variant="bad">{gettext("bad")}</.pill>
            <.pill variant="info">{gettext("info")}</.pill>
            <.pill variant="mut">{gettext("mut")}</.pill>
          </div>

          <div class="gtitle" id="metrics"><h3>{gettext("Metrics")}</h3></div>
          <div class="metrics">
            <.metric label={gettext("MRR")} value="$12,400" delta="+8%" sub={gettext("monthly recurring")} spark={[40, 52, 48, 63, 58, 71, 80]} />
            <.metric label={gettext("Tickets")} value={42} />
          </div>

          <div class="gtitle" id="table"><h3>{gettext("Data table")}</h3></div>
          <.data_table>
            <:head>
              <th>{gettext("Name")}</th>
              <th>{gettext("Status")}</th>
            </:head>
            <tr>
              <td>{gettext("Example row")}</td>
              <td><.pill variant="ok">{gettext("active")}</.pill></td>
            </tr>
          </.data_table>

          <div class="gtitle" id="progress"><h3>{gettext("Progress")}</h3></div>
          <div class="card" style="padding:18px">
            <.progress value={68} label="68%" />
          </div>

          <div class="gtitle" id="banners"><h3>{gettext("Banners")}</h3></div>
          <.mask_bar chip={gettext("TTL 14:32 · reason: support")}>
            <.sentence text={gettext("<b>Masked impersonation.</b> Personal data renders •••• by default.")} />
          </.mask_bar>
          <.token_blind_bar chip={gettext("no reveal path · k ≥ 5")}>
            <.sentence text={gettext("<b>Token-blind aggregate plane.</b> No pii_ column by construction.")} />
          </.token_blind_bar>
        </div>
      </.app_shell>
    </div>
    """
  end
end
