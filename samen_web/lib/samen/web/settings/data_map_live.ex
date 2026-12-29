defmodule Samen.Web.Settings.DataMapLive do
  @moduledoc false
  # What the app stores for the organization, for its owners and admins: `<settings>/privacy/data-map`, mounted by `samen_settings_routes`
  # (`Samen.DataMap.Organization`). It is made from the code and reads no row; a personal field is shown by its name, never by a value.
  use Phoenix.LiveView, log: false
  use Gettext, backend: Samen.Web.Gettext

  import Samen.Web.Settings.PrivacyPage, except: [mount: 4, params: 3, load: 2]

  alias Samen.DataMap.Organization
  alias Samen.Web.Settings.PrivacyPage

  @doc "What the page before this one calls the way here."
  def link_text, do: gettext("What this app stores")

  @impl true
  def mount(params, session, socket), do: {:ok, PrivacyPage.mount(params, session, socket, kinds: [])}

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, PrivacyPage.params(params, assign(socket, kinds: []), &map/1)}

  defp map(socket), do: assign(socket, kinds: Organization.kinds())

  @doc false
  def actor_regained(socket), do: PrivacyPage.load(socket, &map/1)
  @doc false
  def actor_lost(socket), do: assign(socket, notice: nil, kinds: [])

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, path: path(assigns.samen_mount), personal: Enum.reject(assigns.kinds, &(&1.personal == [])), rest: Enum.filter(assigns.kinds, &(&1.personal == [])))

    ~H"""
    <.frame id="settings-data-map" title={gettext("What this app stores")} page={assigns}>
      <p><a href={link_to(@path, org: @org_id)} id="data-map-back">{gettext("All records")}</a></p>
      <p style="color:var(--muted)">
        {gettext("This list is made from the app itself, so it is always what the app can store. It shows no stored value. Use it for your record of processing, or to answer a customer.")}
      </p>
      <p><a href={"data:text/csv;charset=utf-8;base64," <> Base.encode64(Organization.csv(@kinds))} download="data-map.csv" class="btn" id="data-map-csv">{gettext("Download as CSV")}</a></p>

      <h3>{gettext("About people")}</h3>
      <p style="color:var(--muted)" id="data-map-vault">
        {gettext("Every field listed here is encrypted with a key of its own for each person. Erasing a person destroys that key. Whoever runs this app sees a mask instead, unless you approve it.")}
      </p>
      <section :for={kind <- @personal} class="card data-map-kind" id={"data-map-#{kind.resource}"} style="padding:14px 16px;margin-bottom:12px">
        <h4 style="margin:0">{kind.label}</h4>
        <p :if={kind.description} style="color:var(--muted);margin:4px 0">{kind.description}</p>
        <ul>
          <li :for={field <- kind.personal} data-field={field.name}><strong>{field.label}</strong><span :if={field.description}>: {field.description}</span></li>
        </ul>
        <.others :if={length(kind.fields) > length(kind.personal)} fields={kind.fields -- kind.personal} title={gettext("The other fields")} />
      </section>

      <h3 :if={@rest != []}>{gettext("Everything else")}</h3>
      <section :for={kind <- @rest} class="data-map-kind" id={"data-map-#{kind.resource}"}>
        <.others fields={kind.fields} title={kind.label} description={kind.description} />
      </section>
    </.frame>
    """
  end

  attr(:title, :string, required: true)
  attr(:description, :string, default: nil)
  attr(:fields, :list, required: true)

  defp others(assigns) do
    ~H"""
    <details>
      <summary>{@title}</summary>
      <p :if={@description} style="color:var(--muted);margin:4px 0">{@description}</p>
      <ul>
        <li :for={field <- @fields} data-field={field.name}><strong>{field.label}</strong><span :if={field.description}>: {field.description}</span></li>
      </ul>
    </details>
    """
  end
end
