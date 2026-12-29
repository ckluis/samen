defmodule Samen.Web.Settings.PrivacyRecordLive do
  @moduledoc false
  # One record: `<settings>/privacy/:id`, mounted by `samen_settings_routes`.
  #
  # It shows who the record is about, what an export of it holds, withholds and leaves out, and what an erasure removes and
  # keeps. The two forms are plain POSTs (`Samen.Web.Settings.PrivacyController`), the same with and without JavaScript: the
  # export answers with the file, the erasure needs the words of `Samen.Web.Settings.Privacy.words/1` typed. Looking at the
  # page decrypts the name and the address only, and is not an export.
  #
  # On the operator plane the name and the address are masked and there are no forms.
  use Phoenix.LiveView, log: false
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.PrivacyPage, except: [mount: 4, params: 3, load: 2]

  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.{Privacy, PrivacyPage}

  @blank [record: nil, failed: nil]

  @impl true
  def mount(params, session, socket), do: {:ok, PrivacyPage.mount(params, session, socket, [id: params["id"]] ++ @blank)}

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, PrivacyPage.params(params, assign(socket, [id: params["id"]] ++ @blank), &record/1)}

  defp record(socket) do
    case Privacy.record_result(socket.assigns.samen_mount, socket.assigns.acting_scope, socket.assigns.id) do
      {:ok, record} -> assign(socket, record: record, failed: nil)
      {:error, reason} -> assign(socket, record: nil, failed: reason)
    end
  end

  @doc false
  def actor_regained(socket), do: PrivacyPage.load(assign(socket, @blank), &record/1)
  @doc false
  def actor_lost(socket), do: assign(socket, [notice: nil] ++ @blank)

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, actor_regained(socket)}
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :path, path(assigns.samen_mount))

    ~H"""
    <.frame id="settings-privacy-record" title={gettext("Personal data of one record")} page={assigns}>
      <p><a href={link_to(@path, org: @org_id)} id="privacy-back">{gettext("All records")}</a></p>
      <p :if={@failed == :not_found} id="privacy-not-found">{Privacy.message(:not_found)}</p>
      <div :if={@failed == :unavailable} id="privacy-unavailable"><.error_state body={Guard.message()} retry_event="retry_load" /></div>

      <div :if={@record}>
        <div id="privacy-record" class="card" style="padding:16px;margin-bottom:16px">
          <h3>{Privacy.label(@record.row.resource)}</h3>
          <dl>
            <div :if={@record.row.name}><dt>{gettext("Name")}</dt><dd id="privacy-name">{name(@record.row)}</dd></div>
            <div :if={@record.row.address}><dt>{gettext("Address")}</dt><dd id="privacy-address">{address(@record.row)}</dd></div>
            <div><dt>{gettext("Record")}</dt><dd>{@record.row.id}</dd></div>
            <div :if={@record.row.archived_at}><dt>{gettext("Archived")}</dt><dd>{at(@record.row.archived_at)}</dd></div>
          </dl>
        </div>

        <div id="privacy-export" class="card" style="padding:16px;margin-bottom:16px">
          <h3>{gettext("Export")}</h3>
          <h4>{gettext("It holds")}</h4>
          <ul id="privacy-holds">
            <li :for={{field, note} <- fields(@record.contents.personal_data)}>{field}<span style="color:var(--muted)">{note}</span></li>
            <li :if={@record.contents.personal_data == []}>{gettext("No protected field has a value.")}</li>
            <li>{gettext("What the audit trail says about this record: who did what and when, without values.")}</li>
          </ul>
          <div :if={@record.contents.withheld != []}>
            <h4>{gettext("It names, and does not show")}</h4>
            <ul id="privacy-withheld"><li :for={{field, _note} <- fields(@record.contents.withheld)}>{gettext("%{field}: a sign-in or signing secret.", field: field)}</li></ul>
          </div>
          <h4>{gettext("It leaves out")}</h4>
          <ul id="privacy-left-out"><li :for={entry <- @record.contents.not_included}>{left_out(entry)}</li></ul>
          <form :if={@can_admin} id="privacy-export-form" method="post" action={"#{@path}/#{@record.row.id}/export"}>
            <.hidden to={"#{@path}/#{@record.row.id}/export"} page={assigns} />
            <button type="submit" class="btn">{gettext("Download the export")}</button>
            <span style="color:var(--muted)">{gettext("The file (JSON) comes at once and is not kept here. The download is on the audit trail.")}</span>
          </form>
        </div>

        <div id="privacy-erase" class="card" style="padding:16px">
          <h3>{gettext("Erasure")}</h3>
          <p :if={@record.erasure} id="privacy-erasure-state">
            <strong>{elem(Privacy.state_words(@record.erasure), 0)}</strong> {gettext("(asked for %{at}).", at: at(@record.erasure.requested_at))} {elem(Privacy.state_words(@record.erasure), 1)}
          </p>
          <div :if={@record.erasable == :ok}>
            <p>
              <.sentence text={gettext("An erasure destroys the key of this record. Nobody can then read its protected fields again, in this app or in its copies. Its lookup indexes and the files uploaded by or about it, as far as the app knows them, are removed too. <strong>It cannot be undone.</strong>")} />
            </p>
            <p>
              {gettext("What stays: the record itself with the columns stored in clear, other records about the same person, and what others wrote about them. Backups made earlier may hold the key until they expire. After a backup is restored, the erasure has to be applied again.")}
            </p>
            <form :if={@can_admin} id="privacy-erase-form" method="post" action={"#{@path}/#{@record.row.id}/erase"}>
              <.hidden to={"#{@path}/#{@record.row.id}/erase"} page={assigns} />
              <label for="privacy-typed"><.sentence text={gettext("Type <code>%{words}</code> to erase this record.", words: Privacy.words(@record.row.id))} /></label>
              <input type="text" name="typed" id="privacy-typed" autocomplete="off" required />
              <button type="submit" class="btn">{gettext("Erase for good")}</button>
            </form>
          </div>
          <p :if={refusal(@record.erasable)} id="privacy-not-erasable">{refusal(@record.erasable)}</p>
        </div>
      </div>
    </.frame>
    """
  end

  # `{field, note}` for each field: a field written several times is held several times, the earlier values included
  defp fields(entries) do
    for {field, values} <- entries |> Enum.group_by(& &1.field) |> Enum.sort() do
      earlier = Enum.count(values, &(&1.current == false))
      {spaced(field), if(earlier > 0, do: " " <> gettext("(and %{count} earlier)", count: earlier), else: "")}
    end
  end

  defp left_out(entry) do
    named = Map.get(entry, :columns) || Map.get(entry, :resources) || []
    count = if entry[:count], do: " " <> gettext("%{count} of this record.", count: entry.count), else: ""
    names = if named == [], do: "", else: " (#{Enum.map_join(named, ", ", &(&1 |> to_string() |> String.replace_prefix("Elixir.", "")))})"
    "#{spaced(entry.kind)}#{names}: #{entry.note}#{count}"
  end

  defp spaced(word), do: Samen.UI.Names.words(to_string(word))

  # a request under way is told by its state
  defp refusal({:error, :already_requested}), do: nil
  defp refusal({:error, reason}), do: Privacy.message(reason)
  defp refusal(:ok), do: nil
end
