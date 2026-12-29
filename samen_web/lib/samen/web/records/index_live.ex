defmodule Samen.Web.Records.IndexLive do
  @moduledoc false
  # The record screen of ONE governed, organisation-scoped resource (ADR-056 D1), mounted on the tenant plane by `samen_records_routes/3` at `/records`.
  #
  # A table of the resource's records (every public and PII attribute and the operator's own fields, newest first, a keyset page of 25), a create form with
  # the same fields, and archive / restore when the resource is archivable. Built on `Samen.Web.ListLive`,
  # `Samen.Web.Records.page/3` (`Samen.Web.Reads.page!/3` + `Samen.Api.PiiResolution`) and the `Samen.UI` kit.
  #
  # ## No client JavaScript is required
  #
  # The create form is a real `method="post"` form to `Samen.Web.Records.RecordsController` carrying the CSRF token; with
  # JavaScript the same form is handled by the `create` event. Both run `Samen.Web.Records.create/4`.
  #
  # ## The one record a link names
  #
  # `?focus=<id>` ("Open" in the table, and the Security page's link from a reveal, `Samen.Web.Settings.RevealTrail.links/4`) shows that record above the
  # table, archived or not, through `Samen.Web.Records.one/3`: the acting organisation's records only, on the same plane as the table.
  #
  # ## Who acts
  #
  # The signed-in person's resolved membership role (`Samen.Web.TenantActor`); the organisation is the one the gate pinned,
  # never a form value. A person below `:member` sees the table without the form and the row controls. The read behind the page
  # (`Samen.Web.Records.page/3`) resolves the vault field masked on the operator plane; this view is mounted on the tenant plane only.
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Automation.StartOn
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.OperatorFields
  alias Samen.Web.Records
  alias Samen.Web.TenantActor
  require TenantActor

  use Samen.Web.ListLive,
    reads: &Samen.Web.Records.page/3,
    sortable: [:inserted_at],
    default_sort: {:inserted_at, :desc},
    page_size: 25
  use Gettext, backend: Samen.Web.Gettext

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id, return_to: nil, form_errors: [], notice: nil, focus_id: focus_id(params)) |> LoadOnce.mounted(session, {org_id, focus_id(params)}, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri), focus_id: focus_id(params)) |> status_notice(Samen.Web.Outcome.code(socket, :records, org_id, params)) |> LoadOnce.params({org_id, focus_id(params)}, &load(&1, org_id))}
  end

  # The outcome code the POST fallback redirects with (`RecordsController`).
  defp status_notice(socket, "saved"), do: assign(socket, notice: gettext("Record saved."), form_errors: [])

  defp status_notice(socket, "invalid"),
    do: assign(socket, notice: nil, form_errors: [gettext("Some values were not accepted. Check the form and try again.")])

  defp status_notice(socket, _nothing), do: socket

  defp focus_id(%{"focus" => id}) when is_binary(id) and id != "", do: id
  defp focus_id(_params), do: nil

  # The record the link names, read again with every load and after a change to a row; nil when no link named one.
  defp assign_focus(%{assigns: %{samen_mount: mount, acting_scope: %Samen.Scope{} = scope}} = socket) do
    id = socket.assigns[:focus_id]
    focus = id && Records.one(mount, scope, id)
    current = with({:ok, %{record: record, archived?: false}} <- focus, do: record.id, else: (_ -> nil))
    socket |> assign(focus: focus) |> StartOn.offer(socket.assigns.resource, current)
  end

  @doc false
  def load(socket, nil) do
    socket
    |> assign(focus: nil)
    |> StartOn.none()
    |> Samen.Web.ListLive.refuse()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil)
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign_resource()
  end

  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} ->
        socket = socket |> assign(no_org: false, org_id: org_id) |> assign_resource()

        # a mount that serves no resource reads nothing: no list context, an empty page
        if socket.assigns.resource_ok? do
          socket |> assign_focus() |> init_list(socket.assigns.samen_mount, socket.assigns.acting_scope)
        else
          socket |> assign(focus: nil) |> StartOn.none() |> Samen.Web.ListLive.refuse() |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
        end

      {:refused, socket} ->
        load_refused(socket, org_id)
    end
  end

  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  @doc false
  def actor_changed(socket), do: socket

  defp load_refused(socket, org_id) do
    socket
    |> StartOn.none()
    |> Samen.Web.ListLive.refuse()
    |> assign(no_org: false, org_id: org_id, focus: nil)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign_resource()
  end

  defp assign_resource(socket) do
    case Records.resource(socket.assigns[:samen_mount]) do
      {:ok, resource} ->
        assign(socket,
          columns: Records.columns(resource),
          fields: Records.form_fields(resource),
          resource: resource,
          operator_form: to_form(%{}, as: "record"),
          archivable?: Records.archivable?(resource),
          resource_ok?: true
        )

      {:error, _} ->
        assign(socket, columns: [], fields: [], resource: nil, operator_form: nil, archivable?: false, resource_ok?: false)
    end
  end

  # -- events ------------------------------------------------------------------------------------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("create", %{"record" => params}, %{assigns: %{can_write: true}} = socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    case Records.create(mount, org_id, scope, params) do
      {:ok, _record} ->
        {:noreply, socket |> assign(form_errors: [], notice: gettext("Record saved.")) |> load(org_id)}

      {:error, {:invalid, messages}} ->
        {:noreply, assign(socket, form_errors: messages, notice: nil)}

      {:error, kind} ->
        {:noreply, assign(socket, form_errors: [Samen.Web.Reads.Guard.write_copy(kind, gettext("save that record"))], notice: nil)}
    end
  end

  def handle_event(event, %{"id" => id}, %{assigns: %{can_write: true}} = socket) when event in ["archive_record", "restore_record"] do
    %{samen_mount: mount, acting_scope: scope} = socket.assigns
    which = if event == "archive_record", do: :archive, else: :restore

    case Records.set_archived(mount, scope, which, id) do
      # The same list again for the same filter, page and archived toggle (`list_retry` re-reads the current state).
      :ok ->
        Samen.Web.ListLive.handle_list_event("list_retry", %{}, assign_focus(assign(socket, form_errors: [], notice: nil)))

      {:error, kind} ->
        what = if which == :archive, do: gettext("archive that record"), else: gettext("restore that record")
        {:noreply, assign(socket, form_errors: [Samen.Web.Reads.Guard.write_copy(kind, what)], notice: nil)}
    end
  end

  def handle_event(event, _params, socket) when event in ["create", "archive_record", "restore_record"] do
    {:noreply, assign(socket, form_errors: [gettext("You don't have permission to change records.")], notice: nil)}
  end

  # -- render ------------------------------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :post_path, post_path(assigns))

    ~H"""
    <div id="records">
      <.app_shell>
        <:sidebar>
          <div class="side-min">
            <b>{CurrentOrg.name(@samen_mount, @org_id)}</b>
            <span>{gettext("Records")}</span>
            <.account_footer mount={@samen_mount} org_id={@org_id} initials="S" />
          </div>
        </:sidebar>

        <.topbar title={gettext("Records")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Records")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Records")} nothing={gettext("there are no records to show")} />
        <% not @resource_ok? -> %>
          <div class="wrap"><div class="gtitle"><h3>{gettext("Records unavailable")}</h3><span class="lane">{gettext("This screen has no record type mounted.")}</span></div></div>
        <% true -> %>
          <div class="wrap">
            <div :if={@notice} id="records-notice" class="card" style="padding:10px 14px;font-size:12px">{@notice}</div>
            <div :if={@form_errors != []} id="records-errors" class="card form-error" role="alert" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              <p :for={message <- @form_errors}>{message}</p>
            </div>

            <section :if={@focus} id="record-focus" class="card" style="padding:14px 16px;margin-bottom:14px">
              <%= case @focus do %>
                <% {:ok, %{record: record, archived?: archived?}} -> %>
                  <div class="gtitle">
                    <h3>{gettext("Record")} <span class="mono">{record.id}</span></h3>
                    <span :if={archived?} class="lane">{gettext("Archived")}</span>
                  </div>
                  <dl>
                    <div :for={c <- @columns} style="margin-bottom:6px">
                      <dt style="font-size:12px;color:var(--muted)">{c.label}</dt>
                      <dd class={"record-#{c.name}"} style="margin:0">{Records.cell(c, record)}</dd>
                    </div>
                  </dl>
                <% {:error, :not_found} -> %>
                  <p>{gettext("The record this link names is not in this organisation.")}</p>
                <% {:error, _} -> %>
                  <p>{Samen.Web.Reads.Guard.message()}</p>
              <% end %>
            </section>
            <StartOn.start_on start_on={@start_on} admin={@can_admin} />

            <div :if={@can_write} id="records-create" class="card" style="padding:14px 16px;margin-bottom:14px">
              <div class="gtitle"><h3>{gettext("New record")}</h3></div>
              <form id="record-form" method="post" action={@post_path} phx-submit="create">
                <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(@post_path)} />
                <div :for={f <- @fields} style="margin-bottom:8px">
                  <label for={"record-#{f.name}"} style="display:block;font-size:12px;color:var(--muted)">{f.label}</label>
                  <%= if f.kind == :checkbox do %>
                    <input type="hidden" name={"record[#{f.name}]"} value="false" />
                    <input type="checkbox" id={"record-#{f.name}"} name={"record[#{f.name}]"} value="true" />
                  <% else %>
                    <input
                      type={if f.kind == :number, do: "number", else: "text"}
                      id={"record-#{f.name}"}
                      name={"record[#{f.name}]"}
                      autocomplete="off"
                      step={if f.kind == :number, do: "any"}
                    />
                  <% end %>
                </div>
                <OperatorFields.inputs resource={@resource} form={@operator_form} />
                <.button type="submit" variant="primary" id="record-submit">{gettext("Save record")}</.button>
              </form>
            </div>

            <div class="gtitle">
              <h3>{gettext("Records")}</h3>
              <span class="n">{length(@page.items)}</span>
              <.button :if={@archivable?} type="button" phx-click="toggle_archived" id="toggle-archived">
                {if @list_state.show_archived, do: gettext("Show current"), else: gettext("Show archived")}
              </.button>
            </div>
            <.list_view
              id="records-list"
              page={@page}
              state={@list_state}
              error={@list_error}
              retry_event="list_retry"
              row_class="record-row"
              filter_placeholder={gettext("Filter records…")}
              empty_text={gettext("No records yet.")}
              empty_icon="□"
              empty_body={gettext("Records you save appear here, newest first.")}
            >
              <:head>
                <th :for={c <- @columns} scope="col">{c.label}</th>
                <th scope="col"><span class="sr-only">{gettext("Actions")}</span></th>
              </:head>
              <:row :let={record}>
                <td :for={c <- @columns} class={"record-cell record-#{c.name}"}>{Records.cell(c, record)}</td>
                <td>
                  <a href={focus_path(@samen_mount, @org_id, record.id)} class="btn" style="text-decoration:none">{gettext("Open")}</a>
                  <%= cond do %>
                    <% not (@can_write and @archivable?) -> %>
                    <% @list_state.show_archived -> %>
                      <.button type="button" phx-click="restore_record" phx-value-id={record.id}>{gettext("Restore")}</.button>
                    <% true -> %>
                      <.button type="button" phx-click="archive_record" phx-value-id={record.id}>{gettext("Archive")}</.button>
                  <% end %>
                </td>
              </:row>
            </.list_view>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp focus_path(mount, org_id, id), do: Samen.Web.Mount.label(mount, :records_path, "/records") <> "?" <> URI.encode_query(org: org_id, focus: id)

  # The POST target names the organisation the page shows; the gate re-validates it against the person's own on arrival.
  defp post_path(%{samen_mount: mount, org_id: org_id}) do
    path = Samen.Web.Mount.label(mount, :records_path, "/records")
    if is_binary(org_id), do: "#{path}?org=#{URI.encode_www_form(org_id)}", else: path
  end
end
