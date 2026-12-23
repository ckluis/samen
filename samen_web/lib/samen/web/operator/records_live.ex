defmodule Samen.Web.Operator.RecordsLive do
  @moduledoc """
  The operator's masked, read-only view of ONE organisation's records at `/operator/records/:org_id` (ADR-056 D4), mounted
  by `samen_operator_routes(..., records: [domain: …, resource: …])` over the resource the tenant's own record screen
  (`Samen.Web.Records.IndexLive`) shows.

  ## Every read asks the session

  `gated_page/3` is the only read. It calls `Samen.Web.Operator.Impersonation.gate/3` itself, at every call: the first
  render, each patch, each list event, each recheck. Its actor is the gate's own (the session's organisation, the operator
  plane, the session's marker); the page has no other source of an actor. Without an active session for the organisation
  there is no row, and the page offers the form that opens one with a reason.

  ## What is shown

  The columns of `Samen.Web.Records.columns/1`. A protected field is `••••`, unless a live grant approved by a different
  person covers the record; then it is clear, and a banner names the record, the approver and the end of the window. The
  filter searches only columns the operator reads in clear.

  ## What stops being shown

  An open page asks again by itself (`recheck_in/4`): when the session or a window on the page ends, and every ten seconds
  while a value is shown in clear, which covers a revoked grant, a closed session and a suspended operator. A read that is
  refused or fails leaves no row on the page.

  ## Nothing is written

  The view has no write handler. An event it does not know, and every write event of the tenant's screen or of
  `Samen.Web.ListLive`, is refused. The only event that writes is `open_session`, the audited session itself.
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Operator.Live

  alias Samen.Web.{ListLive, ListState, Mount, Operator, Page, Records}
  alias Samen.Web.Operator.Impersonation
  alias Samen.Web.Reads.Guard

  use Samen.Web.ListLive,
    reads: &__MODULE__.gated_page/3,
    sortable: [:inserted_at],
    default_sort: {:inserted_at, :desc},
    page_size: 25

  @list_events ~w(sort filter paginate toggle_archived list_retry)
  @clear_recheck_ms 10_000
  @read_only "This view is read-only. Nothing was changed."

  @impl true
  def mount(params, session, socket) do
    socket =
      socket
      |> assign_mount(session)
      |> Impersonation.assign_identity(session, params)
      |> assign(org_id: Map.get(params, "org_id"), recheck_timer: nil)
      |> attach_events()

    {:ok, withhold(socket, :denied)}
  end

  # The read runs here, once per request: the router calls it after `mount/3` and for every patch.
  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, load(socket, Map.get(params, "org_id"))}

  @doc false
  def load(socket, org_id) do
    socket = assign(socket, org_id: org_id, open_error: nil)
    mount = records_mount(socket.assigns[:samen_mount])

    case Records.resource(mount) do
      {:ok, resource} ->
        socket
        |> assign(resource_ok?: true, columns: Records.columns(resource), archivable?: Records.archivable?(resource))
        |> init_list(asks(socket, mount), %{org_id: org_id})
        |> settle()

      {:error, :unknown_resource} ->
        socket |> withhold(:denied) |> assign(resource_ok?: false)
    end
  end

  # The records mount the operator mount names (`records:` of `samen_operator_routes/2`); a request names nothing.
  defp records_mount(%Mount{} = mount) do
    domain = Mount.label(mount, :records_domain, mount.domain)
    Mount.new(:records, domain, mount.repo, labels: %{records_resource: Mount.label(mount, :records_resource, nil)})
  end

  defp records_mount(_mount), do: nil

  # What `gated_page/3` is given in place of a mount: who asks, for which organisation, over which records. It holds no
  # actor. (It is no `%Mount{}`, so `ListLive` counts no search of the operator's as the organisation's own.)
  defp asks(socket, mount) do
    %{
      records: mount,
      operator_id: socket.assigns[:samen_operator_id],
      org_id: socket.assigns.org_id,
      otp_app: Operator.otp_app(socket.assigns.samen_mount)
    }
  end

  @doc """
  One page of the organisation's records for the operator who asks: the impersonation gate, then `Samen.Web.Records.page/3`
  as the actor the gate returned. Refused or unavailable, it is a page with no row that is marked failed.
  """
  @spec gated_page(map(), term(), ListState.t()) :: Page.t()
  def gated_page(%{operator_id: operator_id, org_id: org_id, otp_app: otp_app, records: mount}, _asked_for, state) do
    case Impersonation.gate(operator_id, org_id, otp_app) do
      {:ok, actor, _session} -> Records.page(mount, Impersonation.read_scope(actor), state)
      _refused -> Guard.failed_page(state, :unavailable)
    end
  end

  # -- after a read ------------------------------------------------------------------------------------------------

  # Every read ends here. A read that brought nothing back leaves nothing on the page (`ListLive` alone keeps the page
  # before it); one that did sets the session line, the open windows and the next recheck.
  defp settle(%{assigns: %{list_error: nil}} = socket) do
    %{samen_operator_id: operator_id, org_id: org_id, page: page, columns: columns} = socket.assigns
    clear = for record <- page.items, clear?(record, columns), do: record.id

    case windows(operator_id, org_id, clear) do
      {:ok, windows} ->
        session = Impersonation.active_entry(operator_id, org_id)

        socket
        |> assign(impersonation: :active, session_info: session, windows: windows, open_error: nil)
        |> schedule(recheck_in(session && session.expires_at, Enum.map(windows, & &1.expires_at), clear != [], DateTime.utc_now()))

      {:error, _} ->
        withhold(socket, :unavailable)
    end
  end

  defp settle(socket) do
    # why the read brought nothing back: the gate's own answer, else the read failed
    case Impersonation.gate_socket(socket, socket.assigns[:samen_operator_id], socket.assigns.org_id) do
      refused when refused in [:denied, :out_of_scope] -> withhold(socket, refused)
      _ -> withhold(socket, :unavailable)
    end
  end

  # A page with no row, for the reason `state`.
  defp withhold(socket, state) do
    defaults = [resource_ok?: true, columns: [], archivable?: false, open_error: nil, list_state: %ListState{}]
    socket = Enum.reduce(defaults, socket, fn {key, value}, acc -> assign_new(acc, key, fn -> value end) end)

    socket
    |> assign(impersonation: state, page: %Page{}, list_error: nil, session_info: nil, windows: [])
    |> schedule(nil)
  end

  defp clear?(record, columns) do
    Enum.any?(columns, fn %{name: name, pii?: pii?} -> pii? and shown?(Map.get(record, name)) end)
  end

  defp shown?(nil), do: false
  defp shown?(%Samen.Masked{}), do: false
  defp shown?(%Ash.ForbiddenField{}), do: false
  defp shown?(_value), do: true

  defp windows(_operator_id, _org_id, []), do: {:ok, []}

  defp windows(operator_id, org_id, ids) do
    Guard.run(:operator_reveal_windows, org_id, fn ->
      operator_id |> Samen.Reveal.Grants.active_windows() |> Enum.filter(&(&1.subject_id in ids))
    end)
  end

  @doc """
  Milliseconds until the page asks again: one second after the first of the session's end and the windows' ends, and at most
  ten seconds while a value is shown in clear or when the session's end is not known.
  """
  @spec recheck_in(DateTime.t() | nil, [DateTime.t()], boolean(), DateTime.t()) :: pos_integer()
  def recheck_in(session_ends, window_ends, clear?, now) do
    ends = for at <- [session_ends | window_ends], at != nil, do: max(DateTime.diff(at, now, :millisecond), 0) + 1_000
    soon = if clear? or is_nil(session_ends), do: [@clear_recheck_ms], else: []
    Enum.min(soon ++ ends)
  end

  # One timer at a time, on the open page only (the first, dead render has nobody to send a message to).
  defp schedule(socket, wait) do
    if ref = socket.assigns[:recheck_timer], do: Process.cancel_timer(ref)
    assign(socket, recheck_timer: if(wait != nil and connected?(socket), do: Process.send_after(self(), :recheck, wait)))
  end

  @impl true
  def handle_info(:recheck, socket), do: {:noreply, list_event("list_retry", %{}, socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  # -- events ------------------------------------------------------------------------------------------------------

  # This hook stands in front of `ListLive`'s own: a list read runs through `settle/1`, and nothing else reaches the mixin.
  defp attach_events(%{private: %{lifecycle: _}} = socket),
    do: attach_hook(socket, :samen_operator_records, :handle_event, &__MODULE__.on_list_event/3)

  defp attach_events(socket), do: socket

  @doc false
  def on_list_event(event, _params, socket) when event in ~w(open_session retry_load), do: {:cont, socket}

  def on_list_event(event, params, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:halt, socket}
  end

  @impl true
  def handle_event("open_session", params, socket) do
    org_id = socket.assigns.org_id

    case Impersonation.open_from_socket(socket, org_id, Map.get(params, "reason")) do
      {:ok, _session} -> {:noreply, load(socket, org_id)}
      {:error, reason} -> {:noreply, assign(socket, open_error: open_error_copy(reason))}
    end
  end

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}
  def handle_event(event, params, socket) when event in @list_events, do: {:noreply, list_event(event, params, socket)}
  def handle_event(_event, _params, socket), do: {:noreply, put_flash(socket, :error, @read_only)}

  defp list_event(event, params, %{assigns: %{resource_ok?: true}} = socket) do
    {:noreply, socket} = ListLive.handle_list_event(event, params, assign(socket, :list_error, :unread))

    # an event that turned out to read nothing (no further page) still asks the session: the same list is read again
    {:noreply, socket} =
      if socket.assigns.list_error == :unread, do: ListLive.handle_list_event("list_retry", %{}, socket), else: {:noreply, socket}

    settle(socket)
  end

  defp list_event(_event, _params, socket), do: socket

  defp open_error_copy(:reason_required), do: "A reason for access is required."
  defp open_error_copy(:not_authorized), do: "Your operator role may not open an impersonation session."
  defp open_error_copy({:pii_shaped_reason, _}), do: "The reason must name the ticket, not the person."
  defp open_error_copy(_), do: "The impersonation session could not be opened."

  # -- render ------------------------------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="operator-records">
      <.app_shell>
        <:sidebar>
          <.operator_sidebar mount={@samen_mount} active={:accounts} />
        </:sidebar>

        <.topbar title="Records" crumbs={["Operator plane", "Records", @org_id || "—"]}>
          <:actions>
            <a href={"#{Mount.label(@samen_mount, :operator_path, "/operator")}/accounts"} id="back-to-accounts" style="font-size:12px;color:#3B4CCA">← Accounts</a>
          </:actions>
        </.topbar>

        <%= cond do %>
          <% not @resource_ok? -> %>
            <div class="wrap"><div class="gtitle"><h3>Records unavailable</h3><span class="lane">This screen has no record type mounted.</span></div></div>
          <% @impersonation == :unavailable -> %>
            <div class="wrap" id="gate-unavailable">
              <.error_state class="gate-unavailable" body={Guard.message()} retry_event="retry_load" />
            </div>
          <% @impersonation == :out_of_scope -> %>
            <div class="wrap">
              <div class="card" id="out-of-scope" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="not-in-scope">This account is not in your scope.</div>
                <p style="color:var(--muted);margin:10px 0 0;font-size:13px">
                  Your operator assignment does not cover this tenant, so its records are not
                  available to you and no impersonation session can be opened for it.
                </p>
                <div :if={@open_error} id="open-error" style="color:#B42318;font-size:12px;margin-top:8px">{@open_error}</div>
              </div>
            </div>
          <% @impersonation == :denied -> %>
            <div class="wrap">
              <div class="card" id="impersonation-required" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="no-session">
                  Access denied — no active impersonation session for this tenant.
                </div>
                <p style="color:var(--muted);margin:10px 0 14px;font-size:13px">
                  Reading one tenant's records needs a short impersonation session, opened with a
                  reason and recorded in the tenant's ledger. Protected fields stay masked.
                </p>
                <div :if={@open_error} id="open-error" style="color:#B42318;font-size:12px;margin-bottom:8px">{@open_error}</div>
                <form phx-submit="open_session" id="open-session-form" style="display:flex;gap:8px;align-items:flex-start">
                  <input type="text" name="reason" id="session-reason-input" aria-label="Reason for access"
                    placeholder="Reason (e.g. ticket #1234)"
                    style="flex:1;padding:8px 10px;border:1px solid #D0D5DD;border-radius:8px;font-size:13px" />
                  <button type="submit" id="start-session-btn" style="padding:8px 14px;border-radius:8px;background:#3B4CCA;color:#fff;font-size:13px">
                    Start session
                  </button>
                </form>
              </div>
            </div>
          <% true -> %>
            <div class="wrap">
              <div :if={@session_info} id="session-accountability" class="card" style="padding:10px 14px;margin-bottom:12px;font-size:12px;color:var(--muted)">
                <b style="color:inherit">Masked impersonation session.</b>
                operator <span class="mono">{@session_info.operator_id}</span>
                · reason: <span id="session-reason">{@session_info.reason}</span>
                · expires <span id="session-expiry">{at(@session_info.expires_at)}</span>
                — recorded in this tenant's audit ledger. Read-only.
              </div>

              <div :if={@windows != []} id="reveal-windows" class="card" role="status" style="padding:10px 14px;margin-bottom:12px;font-size:12px">
                <b>Shown in clear on this page:</b> all protected fields of these records, until the window ends.
                <p :for={w <- @windows} class="mono" style="margin:6px 0 0;font-size:11px">
                  record {w.subject_id} · approved by {w.granted_by} · until {at(w.expires_at)}
                </p>
              </div>

              <div class="gtitle">
                <h3>Records</h3>
                <span class="n">{length(@page.items)}</span>
                <.button :if={@archivable?} type="button" phx-click="toggle_archived" id="toggle-archived">
                  {if @list_state.show_archived, do: "Show current", else: "Show archived"}
                </.button>
              </div>
              <.list_view
                id="operator-records-list"
                page={@page}
                state={@list_state}
                row_class="record-row"
                filter_placeholder="Filter records…"
                empty_text="No records."
                empty_icon="□"
                empty_body="This tenant has no records to show here."
              >
                <:head>
                  <th :for={c <- @columns} scope="col">{c.label}</th>
                </:head>
                <:row :let={record}>
                  <td :for={c <- @columns} class={"record-cell record-#{c.name}"}>{Records.cell(Map.get(record, c.name))}</td>
                </:row>
              </.list_view>
            </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp at(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M") <> " UTC"
end
