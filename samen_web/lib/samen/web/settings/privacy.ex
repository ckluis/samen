defmodule Samen.Web.Settings.Privacy do
  @moduledoc """
  Export and erasure of what an organisation holds about a person: what the pages under `/settings/privacy` read, and the
  two decisions their forms post. The kernel does the work: `Samen.Dsar` (the export), `Samen.Dsar.People` (finding a
  record), `Samen.Erasure.Requests` (asking for an erasure, and its state).

  A decision is made from WHO the session says is acting (`Samen.Web.Settings.Reads.party/3`), never from a posted person:
  an active owner or admin on the tenant plane. The operator plane is refused before anything is read. A record of another
  organisation answers like an unknown one.

  An export is the answer to the request that asked for it. It is not stored, mailed or linked, and without its row on the
  audit chain there is none (`Samen.Dsar.export_subject/2`).
  """
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Dsar
  alias Samen.Dsar.People
  alias Samen.Erasure.Requests
  alias Samen.Scope.Role
  alias Samen.Web.{CurrentOrg, Mount}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Reads

  @type refusal :: :operator_plane | :admin_required | :wrong_words | :unavailable | Requests.refusal()

  # -- what the pages read -------------------------------------------------------

  @doc "The kinds of records that are about a person, as `{name, label}`, `name` being what a link carries."
  @spec kinds() :: [{String.t(), String.t()}]
  def kinds, do: People.kinds() |> Enum.map(&{inspect(&1), label(&1)}) |> Enum.sort_by(&elem(&1, 1))

  @doc "How a kind reads: `Person (Crm)` for `MyApp.Crm.Person`."
  @spec label(module()) :: String.t()
  def label(resource) do
    case resource |> Module.split() |> Enum.reverse() do
      [name, scope | _] -> "#{spaced(name)} (#{spaced(scope)})"
      [name] -> spaced(name)
    end
  end

  defp spaced(name), do: name |> Macro.underscore() |> Samen.UI.Names.words()

  defp resource(kind), do: Enum.find(People.kinds(), &(inspect(&1) == kind))

  @doc "One page of the records of `kind` in `scope`'s organisation: `{:ok, %{rows:, next:}}`. An unknown kind has none."
  @spec page_result(Mount.t(), Samen.Scope.t(), String.t() | nil, String.t() | nil) :: Guard.result(map())
  def page_result(mount, scope, kind, cursor) do
    Guard.run(:settings_privacy_people, scope, fn ->
      with_kind(kind, &People.page(&1, scope.actor.org_id, scope.actor, repo: mount.repo, after: cursor))
    end)
  end

  @doc "The records of `kind` that `text` names among the next `Samen.Dsar.People.scan_size/0` after `cursor`."
  @spec search_result(Mount.t(), Samen.Scope.t(), String.t() | nil, String.t(), String.t() | nil) :: Guard.result(map())
  def search_result(mount, scope, kind, text, cursor) do
    Guard.run(:settings_privacy_search, scope, fn ->
      with_kind(kind, &People.search(&1, scope.actor.org_id, scope.actor, text, repo: mount.repo, after: cursor))
    end)
  end

  defp with_kind(kind, read) do
    case resource(kind) do
      nil -> %{rows: [], next: nil, scanned: 0}
      resource -> read.(resource)
    end
  end

  @doc """
  One record: who it is (`row`), what an export would hold (`contents`), whether its erasure may be asked for
  (`erasable`: `:ok` or the refusal) and the newest erasure asked for (`erasure`, or `nil`).
  """
  @spec record_result(Mount.t(), Samen.Scope.t(), term()) :: {:ok, map()} | {:error, :not_found | :unavailable}
  def record_result(mount, scope, id) do
    org_id = scope.actor.org_id

    with {:ok, id} <- Guard.cast_id(id),
         {:ok, %{} = record} <- Guard.run(:settings_privacy_record, scope, fn -> read_record(mount, scope, id, org_id) end) do
      {:ok, record}
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp read_record(mount, scope, id, org_id) do
    with {:ok, %{organization: %{checked: true}} = contents} <- Dsar.contents(id, repo: mount.repo, org_id: org_id),
         %{} = row <- People.find(id, org_id, scope.actor, repo: mount.repo) do
      %{
        row: row,
        contents: contents,
        erasable: Requests.check(id, org_id, repo: mount.repo),
        erasure: org_id |> Requests.states(repo: mount.repo, subject_id: id, limit: 1) |> Map.fetch!(:rows) |> List.first()
      }
    else
      _not_this_organisations -> nil
    end
  end

  @doc "The erasures `scope`'s organisation asked for, the newest first, each with `:who`, the name of the person who asked."
  @spec erasures_result(Mount.t(), Samen.Scope.t(), String.t() | nil) :: Guard.result(map())
  def erasures_result(mount, scope, cursor) do
    Guard.run(:settings_privacy_erasures, scope, fn ->
      page = Requests.states(scope.actor.org_id, repo: mount.repo, before: seq(cursor))
      people = page.rows |> Enum.map(& &1.requested_by) |> Enum.uniq() |> Map.new(&{&1, name_of(mount, scope, &1)})
      %{page | rows: Enum.map(page.rows, &Map.put(&1, :who, people[&1.requested_by]))}
    end)
  end

  defp name_of(mount, scope, id) do
    with %{name: name} <- People.find(id, scope.actor.org_id, scope.actor, repo: mount.repo, domains: [people_domain(mount)]), do: name
  end

  # the domain the people of the app are in, which is the framework's when the app uses its Identity
  defp people_domain(mount), do: Ash.Resource.Info.domain(Mount.resource(mount, User))

  defp seq(cursor) do
    case Integer.parse(cursor || "") do
      {seq, ""} when seq >= 0 and seq < 9_223_372_036_854_775_807 -> seq
      _none -> nil
    end
  end

  # -- the decisions -------------------------------------------------------------

  @doc """
  The export of the record `id` for `org_id`, asked for by `party`: `{:ok, %{id:, json:}}` once it is on the audit chain.
  """
  @spec export(Mount.t(), String.t() | nil, Reads.party(), term()) :: {:ok, %{id: String.t(), json: String.t()}} | {:error, refusal()}
  def export(mount, org_id, party, id) do
    decide(mount, org_id, party, id, :settings_privacy_export, fn id, actor ->
      opts = [repo: mount.repo, org_id: org_id]

      with {:ok, %{organization: %{checked: true}}} <- Dsar.contents(id, opts),
           {:ok, bundle} <- Dsar.export_subject(id, opts ++ [plane: :tenant, actor_id: actor.id]) do
        {:ok, %{id: id, json: json(bundle)}}
      else
        {:error, {:audit_write_failed, _}} -> {:error, :unavailable}
        _not_this_organisations -> {:error, :not_found}
      end
    end)
  end

  # A composite value (a name, addresses) is JSON text in the vault: in the file it is a structure, not text in text.
  defp json(bundle) do
    data = Enum.map(bundle.personal_data, fn entry -> Map.update!(entry, :value, &structured/1) end)
    Jason.encode!(%{bundle | personal_data: data}, pretty: true)
  end

  defp structured(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) -> decoded
      _text -> value
    end
  end

  defp structured(value), do: value

  @doc "Ask for the erasure of the record `id` as `party`, who typed `typed` (`words/1`). `:ok` when it is under way."
  @spec erase(Mount.t(), String.t() | nil, Reads.party(), term(), term()) :: :ok | {:error, refusal()}
  def erase(mount, org_id, party, id, typed) do
    decide(mount, org_id, party, id, :settings_privacy_erase, fn id, actor ->
      if typed?(id, typed) do
        case Requests.request(id, org_id, actor.id, repo: mount.repo) do
          {:error, {:not_recorded, _reason}} -> {:error, :unavailable}
          answer -> answer
        end
      else
        {:error, :wrong_words}
      end
    end)
  end

  @doc "What a person types to start the erasure of `id`: the word, and the end of the id, so that it is about this record."
  @spec words(String.t()) :: String.t()
  def words(id), do: "ERASE " <> String.slice(id, -8, 8)

  defp typed?(id, typed) when is_binary(typed), do: String.upcase(String.trim(typed)) == String.upcase(words(id))
  defp typed?(_id, _typed), do: false

  defp decide(%Mount{plane: %{kind: :operator}}, _org_id, _party, _id, _name, _fun), do: {:error, :operator_plane}
  defp decide(_mount, nil, _party, _id, _name, _fun), do: {:error, :admin_required}

  defp decide(mount, org_id, party, id, name, fun) do
    with {:ok, actor} <- admin(mount, org_id, party.ref),
         {:ok, id} <- Guard.cast_id(id) do
      case Guard.write(name, org_id, fn -> fun.(id, actor) end) do
        {:error, :forbidden} -> {:error, :unavailable}
        answer -> answer
      end
    end
  end

  # The dev legs (`?user=`, the host-wired label) name nobody on an armed host, whatever produced the reference.
  defp admin(mount, org_id, ref) do
    if match?({:dev, _}, ref) and CurrentOrg.tenant_gate_armed?(mount) do
      {:error, :admin_required}
    else
      case Reads.actor_in_org(mount, org_id, ref) do
        {:ok, %{role: role} = actor} -> if Role.at_least?(role, :admin), do: {:ok, actor}, else: {:error, :admin_required}
        {:error, :unavailable} -> {:error, :unavailable}
        _nobody -> {:error, :admin_required}
      end
    end
  end

  # -- words -----------------------------------------------------------------------

  defp messages, do: %{
    "asked" => gettext("The erasure was asked for. It runs in the background; this page shows its state."),
    "operator_plane" => gettext("Exporting and erasing a person's data are tenant-plane actions."),
    "admin_required" => gettext("An admin role is required to export or erase a person's data."),
    "wrong_words" => gettext("The words did not match. Nothing was erased."),
    "not_found" => gettext("There is no such record in this organisation."),
    "owner_unknown" => gettext("This record names no organisation, so it cannot be erased from here."),
    "not_personal" => gettext("This record holds sign-in or signing secrets only, no data about a person."),
    "still_member" => gettext("This person is still a member of the organisation. Remove them on the Members page first."),
    "already_requested" => gettext("The erasure of this record was already asked for."),
    "already_erased" => gettext("This record was already erased."),
    "needs_script" => gettext("Searching needs JavaScript. Without it, page through the list or open a record by its id."),
    "unavailable" => gettext("That could not be done right now. Nothing was changed; try again.")
  }

  @doc "The words for an outcome, or for the same as a redirect's `status` code; `nil` for anything else."
  @spec message(term()) :: String.t() | nil
  def message(code) when is_atom(code) and not is_nil(code), do: Map.get(messages(), Atom.to_string(code))
  def message(code) when is_binary(code), do: Map.get(messages(), code)
  def message(_code), do: nil

  @doc "The state of an erasure (`Samen.Erasure.Requests.states/2`) as `{short, sentence}`."
  @spec state_words(Requests.state()) :: {String.t(), String.t()}
  def state_words(%{state: :waiting, overdue: false}), do: {gettext("waiting"), gettext("The erasure waits for its turn in the background.")}

  def state_words(%{state: :waiting}),
    do: {gettext("waiting too long"), gettext("The erasure has not started for more than 15 minutes. Background work may not be running: ask the operator of this app.")}

  def state_words(%{state: :unfinished}),
    do: {gettext("started, not finished"), gettext("The erasure started and has not finished. It is tried again by itself. The fields may be unreadable already.")}

  def state_words(%{state: :stopped}), do: {gettext("stopped"), gettext("The erasure is not running any more and did not finish. Ask for it again.")}
  def state_words(%{state: :refused, reason: reason}), do: {gettext("not done"), gettext("The erasure could not be done: %{reason} Then ask for it again.", reason: refused(reason))}

  def state_words(%{state: :done, outcome: "absent"}),
    do: {gettext("erased, no key"), gettext("No key existed for this record, so no protected value was held. Its other personal columns were cleared.")}

  def state_words(%{state: :done, outcome: "key_lost"}),
    do: {gettext("erased, key lost"), gettext("The key was on record as lost before the erasure. The app can no longer read the fields. That no copy of the key exists is not known.")}

  def state_words(%{state: :done, backups: :complete}), do: {gettext("complete"), gettext("The key is destroyed, and no backup holds it any more.")}

  def state_words(%{state: :done, backups: {:pending, until}}) do
    day = Samen.Format.datetime(until, zone_name: true)
    {gettext("erased here, backups until %{day}", day: day), gettext("The app can no longer read the fields. Backups may still hold the key until %{day}; the erasure is complete then.", day: day)}
  end

  def state_words(%{state: :done, backups: backups}),
    do: {gettext("erased here, end not known"), gettext("The app can no longer read the fields. When no backup holds the key any more is not known: %{reason}", reason: unknown(backups))}

  defp unknown(:retention_not_declared), do: gettext("the operator of this app has not declared how long backups are kept.")
  defp unknown(:key_folder_open), do: gettext("the key folder the keys were imported from still exists, and the operator has to destroy it.")
  defp unknown(_cannot_say), do: gettext("the key store could not say.")

  defp refused("key_missing"), do: gettext("the key store has no key for this record. The operator of this app has to look into it.")
  defp refused("key_store_mismatch"), do: gettext("the app is connected to another key store than its database. The operator has to repair that.")
  defp refused("index_not_registered"), do: gettext("a lookup index of the app is not registered for erasure. Its developers have to register it.")
  defp refused("file_hold_invalid"), do: gettext("the app does not say in a valid way which files must be kept. Its developers have to correct it.")
  defp refused("reference_lost"), do: gettext("an earlier attempt broke off, and the operator has to review what it left.")
  defp refused("attempts_used_up"), do: gettext("every attempt failed. The operator of this app has to look into it.")
  defp refused("still_member"), do: gettext("the person is a member of the organisation again. Remove them first.")
  defp refused("not_found"), do: gettext("the record was not there any more.")
  defp refused(_other), do: gettext("the operator of this app has to look into it.")
end
