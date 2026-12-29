defmodule Samen.Web.Settings.PrivacyLive do
  @moduledoc false
  # Finding the record an export or an erasure is about: `<settings>/privacy`, mounted by `samen_settings_routes`.
  #
  # An owner or an admin chooses a kind of record, pages through it, searches it by name or address, or opens any record by
  # its id. Names are encrypted, so a search opens records one after the other, `Samen.Dsar.People.scan_size/0` a step, and
  # says how far it came. The text of a search stands in no URL and, with this page's own logging off, in no log.
  #
  # On the operator plane names and addresses are masked and there is no search.
  use Phoenix.LiveView, log: false
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.Live, only: [operator_plane?: 1]
  import Samen.Web.Settings.PrivacyPage, except: [mount: 4, params: 3, load: 2]

  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.{Privacy, PrivacyPage}

  @blank [kinds: [], kind: nil, rows: [], next: nil, failed: false, q: nil, scanned: 0]

  @impl true
  def mount(params, session, socket), do: {:ok, PrivacyPage.mount(params, session, socket, [cursor: nil, asked_kind: nil] ++ @blank)}

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, [cursor: params["after"], asked_kind: params["kind"]] ++ @blank)
    {:noreply, PrivacyPage.params(params, socket, &people/1)}
  end

  defp people(socket) do
    kinds = Privacy.kinds()
    names = Enum.map(kinds, &elem(&1, 0))
    kind = if socket.assigns.asked_kind in names, do: socket.assigns.asked_kind, else: List.first(names)
    socket = assign(socket, kinds: kinds, kind: kind)

    case Privacy.page_result(socket.assigns.samen_mount, socket.assigns.acting_scope, kind, socket.assigns.cursor) do
      {:ok, page} -> assign(socket, rows: page.rows, next: page.next, failed: false)
      {:error, _} -> assign(socket, failed: true)
    end
  end

  @doc false
  def actor_regained(socket), do: PrivacyPage.load(assign(socket, @blank), &people/1)
  @doc false
  def actor_lost(socket), do: assign(socket, [notice: nil] ++ @blank)

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, actor_regained(socket)}

  def handle_event("search", %{"q" => q}, socket) when is_binary(q) do
    if String.trim(q) == "",
      do: {:noreply, actor_regained(socket)},
      else: {:noreply, search(assign(socket, q: q, rows: [], scanned: 0), nil)}
  end

  def handle_event("search_on", _params, %{assigns: %{q: q, next: next}} = socket) when is_binary(q) and is_binary(next),
    do: {:noreply, search(socket, next)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # the actor hook has resolved who acts for this very event; the search is an admin's, on the tenant plane
  defp search(%{assigns: %{can_admin: true} = page} = socket, cursor) do
    case Privacy.search_result(page.samen_mount, page.acting_scope, page.kind, page.q, cursor) do
      {:ok, found} -> assign(socket, rows: page.rows ++ found.rows, next: found.next, scanned: page.scanned + found.scanned, failed: false)
      {:error, _} -> assign(socket, failed: true)
    end
  end

  defp search(socket, _cursor), do: assign(socket, @blank)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :path, path(assigns.samen_mount))

    ~H"""
    <.frame id="settings-privacy" title={gettext("Personal data")} page={assigns}>
      <p style="color:var(--muted)">
        {gettext("Export or erase what this organisation holds about a person. Each record stands for itself: somebody who is a contact and a member has two, and each is exported and erased on its own.")}
      </p>
      <p><a href={link_to(@path <> "/erasures", org: @org_id)} id="privacy-erasures-link">{gettext("Erasures asked for so far")}</a></p>
      <p><a href={link_to(@path <> "/data-map", org: @org_id)} id="privacy-data-map-link">{Samen.Web.Settings.DataMapLive.link_text()}</a></p>

      <p :if={@kinds == []} id="privacy-no-kinds" style="color:var(--muted)">{gettext("This app keeps no kind of record about people.")}</p>

      <nav :if={@kinds != []} id="privacy-kinds" aria-label={gettext("Kinds of records")} style="margin-bottom:12px">
        <a
          :for={{name, label} <- @kinds}
          href={link_to(@path, org: @org_id, kind: name)}
          class={if name == @kind, do: "btn primary", else: "btn"}
          aria-current={if name == @kind, do: "page"}
        >{label}</a>
      </nav>

      <form :if={@kinds != [] and not operator_plane?(@samen_mount)} id="privacy-search" phx-submit="search" method="post" action={@path <> "/search"} style="margin-bottom:12px">
        <.hidden to={@path <> "/search"} page={assigns} />
        <input type="search" name="q" value={@q} aria-label={gettext("Name or address")} placeholder={gettext("Name or address")} autocomplete="off" />
        <button type="submit" class="btn">{gettext("Search")}</button>
        <a :if={@q} href={link_to(@path, org: @org_id, kind: @kind)} class="btn" id="privacy-search-clear">{gettext("Show all")}</a>
      </form>

      <table :if={@kinds != []} id="privacy-table" class="tbl">
        <thead>
          <tr>
            <th scope="col">{gettext("Name")}</th>
            <th scope="col">{gettext("Address")}</th>
            <th scope="col">{gettext("Record")}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={"privacy-row-#{row.id}"}>
            <td>{name(row)}</td>
            <td>{address(row)}</td>
            <td>
              <a href={link_to(@path <> "/" <> row.id, org: @org_id)}>{row.id}</a>
              <span :if={row.archived_at} class="status-pill">{gettext("archived")}</span>
            </td>
          </tr>
          <tr :if={@failed} id="privacy-unavailable">
            <td colspan="3"><.error_state body={Guard.message()} retry_event="retry_load" /></td>
          </tr>
          <tr :if={@rows == [] and not @failed}>
            <td colspan="3" id="privacy-empty" style="color:var(--muted)">{if @q, do: gettext("Nothing found so far."), else: gettext("There is nobody on this page of the list.")}</td>
          </tr>
        </tbody>
      </table>

      <p :if={@q} id="privacy-scanned" role="status" style="margin-top:12px">
        {if @next, do: gettext("%{scanned} records searched, and there are more.", scanned: @scanned), else: gettext("All %{scanned} records searched.", scanned: @scanned)}
        <button :if={@next} type="button" class="btn" phx-click="search_on" id="privacy-search-on">{gettext("Search on")}</button>
      </p>
      <p :if={@next && !@q} style="margin-top:12px">
        <a href={link_to(@path, org: @org_id, kind: @kind, after: @next)} class="btn" id="privacy-next">{gettext("Next page")}</a>
      </p>
      <p style="color:var(--muted);margin-top:12px">
        {gettext("Any other record with protected fields, a message for example, opens by its id:")} <code>{@path}/ID</code>
      </p>
    </.frame>
    """
  end
end
