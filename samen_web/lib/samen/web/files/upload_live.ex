defmodule Samen.Web.Files.UploadLive do
  @moduledoc """
  Framework file UPLOAD LiveView (WS-E E2.1; ADR-026 §2 decision 2; AC-G14-1/7).
  Mounted at `/files` by `Samen.Web.Router.samen_files_routes/3`.

  ## Upload path — the ONLY governed create path

  `allow_upload/3` registers the LiveView upload entry; `consume_uploaded_entry/3`
  reads the consumed bytes and hands them (with filename + content_type) directly to
  `Samen.Files.upload/3` — the ONE governed chokepoint. The LiveView NEVER writes a
  `storage_key` directly; it never touches an Ash changeset for the `File` resource.

  This makes the following invariants structural rather than conventional:

    * Size/type limits (deny-by-default) run BEFORE `Storage.put/3` — the LiveView
      surfaces the resulting error honestly in the UI.
    * A fresh file lands `:quarantined` (the resource default; this LiveView never
      overrides it to `:active`).
    * The `file.uploaded` audit event is written by the chokepoint (token-only: status
      enum + ids, never filename or key).

  ## Error surfacing

  `{:error, {:content_type_not_allowed, _ct}}` → an inline validation error ("file
  type not permitted"). `{:error, {:too_large, _, max}}` → an inline size-exceeded
  error. All other `{:error, reason}` → a generic upload-failed message. Errors are
  HONEST: a bad file is refused before any byte is stored; an upload that did not land
  is never reported as success, and one that landed is never reported as failed.

  A file the browser may not send (too large) is named when it is picked, and an upload
  of it is refused in words: `consume_uploaded_entries/3` raises on an unfinished entry.

  When this deployment cannot take a file at all (`Samen.Files.ready/1`: no `File`
  resource, no allowed types, no place to keep the bytes) the page says so in place of
  the form, before anybody picks a file.

  ## PII posture — write surface (not a preview surface)

  No PII is rendered here: the upload form shows no filename from storage. A subsequent
  visit to `PreviewLive` renders the filename through `PiiResolution` (ADR-026 §2
  decision 4). There is no masking invariant on the write surface itself — the filename
  a user types is their own plaintext input.

  ## Plane posture

  Upload affordances are offered on the tenant plane only (`Files.Live.writable?/1`).
  POSTURE only — the kernel's `ChokepointGuard` + governed create action enforce
  regardless of plane.
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Files.Live, only: [assign_mount: 2, files_sidebar: 1, writable?: 1, file_path: 3]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.TenantActor
  require TenantActor

  use Samen.Web.ListLive,
    resource: File,
    reads: &Samen.Web.Files.Reads.files_page/3,
    sortable: [:inserted_at, :status, :content_type],
    filter_fields: [:content_type],
    choices: [status: [:quarantined, :active, :infected, :archived, :deleted]],
    default_sort: {:inserted_at, :desc}
  use Gettext, backend: Samen.Web.Gettext

  # One file per upload. The size the browser is held to is the host's own limit (`Samen.Files.limits/1`);
  # the enforcement is in `Samen.Files.upload/3`.
  @upload_ref :file_upload

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)

    socket =
      socket
      # `upload_ref` is a CONSTANT the render reads (`@uploads[@upload_ref]`); assign it in
      # mount so the DISCONNECTED dead render (a JS-less host — the generated app ships no
      # asset pipeline, ADR-022) resolves it instead of raising `key :upload_ref not found`.
      # `@uploads` itself is supplied by `allow_upload/3` below on both the dead + live renders.
      |> assign(org_id: org_id, upload_result: nil, upload_error: nil, upload_ref: @upload_ref)
      |> allow_upload(@upload_ref,
        accept: :any,
        max_entries: 1,
        max_file_size: Samen.Files.limits().max_bytes
      )
      |> LoadOnce.mounted(session, org_id, &load(&1, org_id))

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)

    socket =
      socket
      |> assign(org_id: org_id, return_to: return_path(uri), upload_result: nil, upload_error: nil)
      |> LoadOnce.params(org_id, &load(&1, org_id))

    {:noreply, socket}
  end

  @doc false
  def load(socket, nil) do
    socket
    |> assign(no_org: no_org?(socket))
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never `Mount.scope/2`'s fixed
  # `:member`. A denial or a failed lookup is a STATE of the page: nothing is listed, nothing can be uploaded.
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} ->
        socket
        |> assign(no_org: false)
        |> init_list(socket.assigns.samen_mount, socket.assigns.acting_scope)

      {:refused, socket} ->
        load_refused(socket)
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket)

  defp load_refused(socket) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> assign(no_org: false, upload_result: nil, upload_error: nil)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  # -- events -------------------------------------------------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("validate", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("upload", _params, socket) do
    %{samen_mount: mount} = socket.assigns

    cond do
      not writable?(mount) ->
        {:noreply, assign(socket, upload_error: gettext("upload not permitted on this plane"))}

      # Uploading is a member's (the kernel's `File` create is `RoleAtLeast :member`); the handler checks it itself.
      not TenantActor.member?(socket) ->
        {:noreply, assign(socket, upload_error: gettext("your role can view files but not upload them"), upload_result: nil)}

      Samen.Files.ready() != :ok ->
        {:noreply, assign(socket, upload_error: not_ready_text(), upload_result: nil)}

      text = entry_error_text(socket) ->
        {:noreply, assign(socket, upload_error: text, upload_result: nil)}

      true ->
        do_upload(socket)
    end
  end

  def handle_event("cancel-upload", %{"ref" => ref}, socket) do
    # A ref the page does not hold (a second click, a crafted event) is nothing to cancel.
    if Enum.any?(socket.assigns.uploads[@upload_ref].entries, &(&1.ref == ref)),
      do: {:noreply, socket |> cancel_upload(@upload_ref, ref) |> assign(upload_error: nil)},
      else: {:noreply, socket}
  end

  # Why the picked file cannot be taken, or nil. An entry the browser was not allowed to send never finishes, and
  # `consume_uploaded_entries/3` raises on an unfinished one.
  defp entry_error_text(socket) do
    conf = socket.assigns.uploads[@upload_ref]

    cond do
      error = Enum.find_value(conf.entries, &List.first(upload_errors(conf, &1))) -> upload_error_text(error)
      error = List.first(upload_errors(conf)) -> upload_error_text(error)
      Enum.any?(conf.entries, &(not &1.done?)) -> gettext("the file has not arrived completely. Try again.")
      true -> nil
    end
  end

  defp upload_error_text(:too_large), do: too_large_text(Samen.Files.limits().max_bytes)
  defp upload_error_text(:too_many_files), do: gettext("choose one file at a time")
  defp upload_error_text(_), do: gettext("upload failed — nothing was saved. Try again.")

  defp too_large_text(max), do: gettext("file exceeds the %{size} size limit", size: format_bytes(max))

  defp not_ready_text, do: gettext("file storage is not configured on this deployment — nothing was saved")

  # What `Samen.Files.upload/3` reads: the organisation and, when a stored person acts, that person. A plane's
  # stand-in id ("broker:…") is no stored id and is left out.
  defp file_scope(%{assigns: %{acting_scope: %{actor: %{org_id: org_id}}}} = socket) do
    case Ecto.UUID.cast(TenantActor.acting_user_id(socket)) do
      {:ok, user_id} -> %{org_id: org_id, actor_id: user_id}
      :error -> %{org_id: org_id}
    end
  end

  defp do_upload(socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns
    scope = file_scope(socket)
    # The rest (file_module, storage, limits) is the host's config, which the engine reads.
    upload_opts = [
      repo: mount.repo
    ]

    results =
      consume_uploaded_entries(socket, @upload_ref, fn %{path: tmp_path}, entry ->
        # LiveView unwraps one `{:ok, _}`: the answer, good or bad, travels inside it.
        {:ok, store(tmp_path, entry, scope, upload_opts)}
      end)

    case results do
      [{:ok, file}] ->
        {:noreply,
         socket
         |> assign(upload_result: file, upload_error: nil)
         |> load(org_id)}

      [{:error, {:content_type_not_allowed, ct}}] ->
        {:noreply, assign(socket, upload_error: gettext("file type not permitted: %{ct}", ct: ct), upload_result: nil)}

      [{:error, {:too_large, _size, max}}] ->
        {:noreply, assign(socket, upload_error: too_large_text(max), upload_result: nil)}

      [{:error, reason}] when reason in [:not_configured, :not_implemented, :no_file_module] ->
        {:noreply, assign(socket, upload_error: not_ready_text(), upload_result: nil)}

      [{:error, _reason}] ->
        # Never `inspect(reason)`: a reason term can carry storage keys and values.
        {:noreply, assign(socket, upload_error: gettext("upload failed — nothing was saved. Try again."), upload_result: nil)}

      _ ->
        {:noreply, assign(socket, upload_error: gettext("no file selected"), upload_result: nil)}
    end
  end

  defp store(tmp_path, entry, scope, opts) do
    with {:ok, binary} <- Elixir.File.read(tmp_path) do
      Samen.Files.upload(scope, %{filename: entry.client_name, content_type: entry.client_type, binary: binary}, opts)
    end
  end

  # -- render -------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="files-upload">
      <.app_shell>
        <:sidebar>
          <.files_sidebar mount={@samen_mount} org_id={@org_id} active={:files} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Files")} crumbs={crumbs(@samen_mount, @org_id)}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Files")} nothing={gettext("there are no files to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Files org: %{org_id}", org_id: @org_id)}</span>

          <div class="wrap">
            <div id="files-upload-panel">
              <div class="gtitle">
                <h3>{gettext("Upload a file")}</h3>
                <span class="lane">{gettext("files are held in quarantine until scanned")}</span>
              </div>

              <%= if @can_write and Samen.Files.ready() != :ok do %>
                <p id="upload-unavailable" style="color:var(--muted)">
                  {gettext("This app cannot take files yet: whoever runs it still has to set up where files are kept.")}
                </p>
              <% end %>

              <%= if not Samen.Files.scanner_set_up?() do %>
                <p id="no-scanner" style="color:var(--muted)">
                  {gettext("This app has no virus scanner, so files stay locked and nobody can open them. Whoever runs the app can set one up.")}
                </p>
              <% end %>

              <%= if @can_write and Samen.Files.ready() == :ok do %>
                <p id="upload-limits" style="font-size:12px;color:var(--muted);margin:0 0 8px">
                  {gettext("One file of up to %{size}. Accepted: %{types}.", size: format_bytes(Samen.Files.limits().max_bytes), types: accepted_types())}
                </p>

                <form id="upload-form" phx-submit="upload" phx-change="validate">
                  <label for={@uploads[@upload_ref].ref} class="sr-only">{gettext("File to upload")}</label>
                  <.live_file_input upload={@uploads[@upload_ref]} />

                  <.button
                    type="submit"
                    variant="primary"
                    id="upload-submit"
                    phx-disable-with={gettext("Uploading…")}
                    disabled={not Enum.any?(@uploads[@upload_ref].entries, & &1.valid?)}
                  >
                    {gettext("Upload")}
                  </.button>
                </form>

                <div :for={entry <- @uploads[@upload_ref].entries} id={"upload-entry-#{entry.ref}"} style="margin-top:8px">
                  <span class="upload-entry-name">{entry.client_name}</span>
                  <progress value={entry.progress} max="100" aria-label={gettext("Upload progress")}>{entry.progress}%</progress>
                  <button type="button" class="btn" phx-click="cancel-upload" phx-value-ref={entry.ref}>{gettext("Remove")}</button>
                  <p :for={error <- upload_errors(@uploads[@upload_ref], entry)} class="upload-entry-error" role="alert" style="color:#B91C1C;margin:4px 0 0">
                    {upload_error_text(error)}
                  </p>
                </div>

                <%= if @upload_error do %>
                  <p id="upload-error" role="alert" style="color:#B91C1C;margin-top:8px">{@upload_error}</p>
                <% end %>

                <%= if @upload_result do %>
                  <p id="upload-success" role="status" style="color:#15803D;margin-top:8px">
                    <.sentence text={gettext("Uploaded — file is <strong>quarantined</strong> pending scan (id: %{id}).", id: @upload_result.id)} />
                    <span :if={Samen.Files.scanner_set_up?()} id="upload-scan-running">{gettext("The scan takes a moment. Reload the page to see its result.")}</span>
                  </p>
                <% end %>
              <% end %>
            </div>

            <div id="files-list-panel" style="margin-top:24px">
              <div class="gtitle">
                <h3>{gettext("Files")}</h3>
                <.list_count page={@page} />
                <span class="lane">{gettext("status · via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="files"
                page={@page}
                state={@list_state}
                row_class="file-row"
                filter_placeholder={gettext("Filter by type…")}
                choices={[%{field: :status, label: gettext("Status"), options: for(s <- [:quarantined, :active, :infected, :archived, :deleted], do: {Samen.UI.Names.name(s), s})}]}
                empty_text={gettext("No files yet.")}
                empty_icon="⊡"
                empty_body={gettext("Upload a file above. All new files are quarantined until a scanner promotes them.")}
              >
                <:head>
                  <th scope="col" style="width:36%">{gettext("Filename")}</th>
                  <th scope="col" style="width:16%">{gettext("Type")}</th>
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="12%" />
                  <th scope="col" style="width:12%">{gettext("Size")}</th>
                  <.sort_header field={:inserted_at} label={gettext("Uploaded")} sort={@list_state.sort} width="16%" />
                  <th scope="col" style="width:8%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={f}>
                  <td class="f-name">{f.filename || "—"}</td>
                  <td class="f-type" style="font-size:12px;color:var(--muted)">{f.content_type || "—"}</td>
                  <td class="f-status">
                    <span class={"status-pill status-#{f.status}"}>{Samen.UI.Names.name(f.status)}</span>
                  </td>
                  <td class="f-size" style="font-size:12px;color:var(--muted)">{format_bytes(f.size_bytes)}</td>
                  <td class="f-uploaded" style="font-size:12px;color:var(--muted)">{uploaded_at(f)}</td>
                  <td class="f-actions">
                    <.link :if={f.status == :active} navigate={file_path(@samen_mount, f.id, @org_id)} id={"preview-#{f.id}"}>
                      {gettext("Preview")}
                    </.link>
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- private ------------------------------------------------------------------

  defp no_org?(socket), do: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil)

  defp crumbs(mount, org_id), do: [CurrentOrg.name(mount, org_id), gettext("Files")]

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  # ".png, .jpg, .pdf": the endings of the accepted types; a type without a known ending is shown as it is.
  defp accepted_types do
    Enum.map_join(Samen.Files.limits().allowed_content_types, ", ", fn type ->
      case MIME.extensions(type) do
        [ext | _] -> "." <> ext
        [] -> type
      end
    end)
  end

  defp format_bytes(nil), do: "—"
  defp format_bytes(n) when n < 1_024, do: "#{n} B"
  defp format_bytes(n) when n < 1_048_576, do: "#{div(n, 1_024)} KB"
  defp format_bytes(n), do: "#{div(n, 1_048_576)} MB"

  defp uploaded_at(%{inserted_at: %DateTime{} = at}),
    do: Samen.Format.datetime(at)

  defp uploaded_at(_), do: "—"
end
