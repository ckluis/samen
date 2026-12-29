defmodule Samen.Web.CRM.ContactsGalleryLive do
  @moduledoc """
  Framework CRM / Contacts GALLERY page — contacts rendered as a responsive CARD GRID (with a
  monogram avatar facet) rather than a table, the G5 GALLERY view and the FIRST client of the
  generic `Samen.UI.gallery/1` (T54/WS-G) over a keyset-bounded `%Samen.Web.Page{}`.

  ## Framework-first (T54)

  This LiveView is THIN wiring over two framework primitives — it re-implements neither the
  bounded keyset read nor the grid layout:

    * READ — `Samen.Web.CRM.Reads.contacts_gallery/4` builds a keyset `%Samen.Web.Page{}` via
      `Samen.Web.Reads.page!/3`: one bounded card-page of contacts (sorted by `:id` so the cursor
      is a non-PII uuid), org-scoped by construction, PII (name/email/phone) plane-resolved AFTER
      paging (tenant clear / operator ••••).
    * RENDER — `Samen.UI.gallery/1` lays that `%Page{}` out as a responsive card grid; this module
      supplies only the CRM-specific `:media` (monogram) + `:card` (name/title) slots and the
      no-JS `?after=` pagination link. Any other resource reuses `gallery/1` at ≈0 LOC.

  ## No-JS pagination floor (ADR-042/T113)

  Pagination is a real `?after=<id>` link on this same route (the keyset cursor is the last
  card's `:id` — a non-PII opaque uuid, safe in a URL where `display_name` would not be), so a
  JS-off client pages by ordinary GET. Every card is server-rendered; there is no JS-only path.

  ## Masking (LOAD-BEARING — 3 proofs in `contacts_gallery_masking_test.exs`)

  Contact cards render VAULT-ROUTED (🔒) PII (`full_name`/`emails`/`phones`). The read resolves
  them through `Samen.Api.PiiResolution` on the actor's plane: tenant reads its own contacts
  CLEAR; an operator-without-grant sees `%Samen.Masked{}` → `••••` (never plaintext, never a
  `vt_*` token in the DOM). `gallery/1` is a dumb renderer — it never unwraps a field; masking is
  the resolver's per-plane decision, asserted with the sanctioned three-part `Samen.MaskingCase`
  proof.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CRM.Live, only: [assign_mount: 2, crm_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.ObjectRef.FieldValue, only: [opaque: 1]

  alias Samen.Web.CRM.Reads
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  alias Samen.Web.ObjectRef.FieldValue
  alias Samen.Web.Page

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    after_id = parse_after(Map.get(params, "after"))
    {:ok, socket |> assign(org_id: org_id, after_id: after_id) |> LoadOnce.mounted(session, {org_id, after_id}, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    after_id = parse_after(Map.get(params, "after"))
    {:noreply, socket |> assign(org_id: org_id, after_id: after_id, return_to: return_path(uri)) |> LoadOnce.params({org_id, after_id}, &load(&1, org_id))}
  end

  @doc false
  def load(socket, org_id, after_id \\ nil)

  def load(socket, nil, _after_id) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      after_id: nil,
      page: %Page{items: [], page_size: 12},
      page_error: nil
    )
    |> assign(acting_scope: nil, actor_state: :ok)
    |> assign_nav(nil)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read.
  def load(socket, org_id, after_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, after_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id, after_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id, nil)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id, nil)

  defp load_refused(socket, org_id, after_id) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      after_id: after_id || socket.assigns[:after_id],
      page: %Page{items: [], page_size: 12},
      page_error: nil
    )
    |> assign_nav(org_id)
  end

  defp load_for(socket, org_id, after_id, scope) do
    mount = socket.assigns.samen_mount
    after_id = after_id || socket.assigns[:after_id]

    # A FAILED read is not "No contacts yet." (WP6): the gallery shows the kit error state + retry.
    page = Reads.contacts_gallery(mount, scope, after_id)
    page_error = if page.error, do: Guard.message()

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, after_id: after_id, page: page, page_error: page_error)
    |> assign_nav(org_id)
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id, socket.assigns.after_id)}
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  # The no-JS pagination links — a real `?after=<last id>` GET (next) + a "first page" reset.
  # `next_href` only when the page has more (the keyset probe row was seen).
  defp assign_nav(socket, org_id) do
    org = if org_id, do: "org=#{org_id}&", else: ""
    page = socket.assigns.page
    last = List.last(page.items)

    next_href =
      if page.has_more and last, do: "?#{org}after=#{last.id}"

    prev_href = if socket.assigns.after_id, do: "?#{String.trim_trailing(org, "&")}"

    assign(socket, next_href: next_href, prev_href: prev_href)
  end

  # `?after=` is a bounded uuid string; a non-uuid is ignored (first page), never trusted.
  defp parse_after(value) when is_binary(value) do
    case Ecto.UUID.cast(String.trim(value)) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp parse_after(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-contacts-gallery">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_contacts} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Contacts — Gallery")} crumbs={crumbs(@samen_mount, @org_id, gettext("Gallery"))} />

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Contacts")} nothing={gettext("there are no contacts to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("CRM org: %{org_id}", org_id: @org_id)}</span>

          <div class="wrap">
            <.gallery
              id="contacts-gallery"
              page={@page}
              prev_href={@prev_href}
              next_href={@next_href}
              error={@page_error}
              retry_event="retry_load"
              empty_text={gettext("No contacts yet.")}
              empty_body={gettext("Contacts you add will appear here as cards.")}
            >
              <:media :let={person}>
                <div class="gcard-mono" aria-hidden="true">{monogram(person)}</div>
              </:media>
              <:card :let={person}>
                <div class="gcard-name mono" id={"contact-card-#{person.id}"}>{person.display_name}</div>
                <div class="gcard-sub">{render_name(person.full_name, person.display_name)}</div>
                <div :if={person.job_title} class="gcard-title">{person.job_title}</div>
                <div class="gcard-email mono">{render_email(person.emails)}</div>
              </:card>
            </.gallery>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("CRM"), gettext("Contacts"), leaf]

  # A monogram from the NON-PII display_name only (never the vaulted full_name) — a leading-
  # letters avatar that carries no secret.
  defp monogram(%{display_name: name}) when is_binary(name) do
    name
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join("", fn part -> String.slice(part, 0, 1) end)
    |> String.upcase()
  end

  defp monogram(_), do: "•"

  # Render the ALREADY-PLANE-RESOLVED vaulted composites (mirrors `Samen.Web.CRM.ContactLive`):
  # a `%Samen.Masked{}` (operator-without-grant) passes STRAIGHT THROUGH so it renders `••••`
  # via `Phoenix.HTML.Safe` — never unwrapped, never plaintext-downgraded. On the tenant plane
  # the field arrives as the clear composite (a JSON string / an `Emails` struct / a list) and is
  # decoded to a display string. This never calls the vault.
  defp render_name(name, _display) when opaque(name), do: name

  defp render_name(name, _display) when is_binary(name) do
    case Jason.decode(name) do
      {:ok, %{"first" => first, "last" => last}} -> String.trim("#{first} #{last}")
      _ -> name
    end
  end

  defp render_name(%Samen.Type.FullName{first: first, last: last}, _display),
    do: String.trim("#{first} #{last}")

  defp render_name(nil, display) when is_binary(display), do: display
  defp render_name(_other, display) when is_binary(display), do: display
  defp render_name(_other, _display), do: "—"

  # Vault-routed cells delegate to the ONE masking-aware formatter, `FieldValue`: a
  # %Masked{} (operator plane) or a replay %Placeholder{} (ADR-052 player) passes through
  # AS-IS and renders its own text (••••, [erased], …) — never "—", which means "no value".
  defp render_email(emails), do: FieldValue.email(emails)
end
