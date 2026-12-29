defmodule Samen.Pii.Lookup do
  @moduledoc """
  Finds the records that hold an email address, or an address of a domain, without decrypting any.

  A vault-routed field cannot be asked for in a query. A resource that has to be found by one says so:

      pii do
        lookup :emails, by: :address
      end

  `by: :address` finds a record by each whole address in the field, `by: :domain` by the domain of each. The CRM's Person has the first
  (the mailbox sync asks whose an email is, `Samen.Mailbox.Match`), Billing's Customer the second (`Samen.CRM.AccountLink`).

  ## What is stored

  No address. The table `pii_lookup` has one row for each record and field, with a fingerprint of each value: HMAC-SHA256 over the
  organization, what the record is found by, and the value normalized as for a sign-in (`Samen.Auth.BlindIndex.normalize/1`), under a key
  derived from the system key in the key store. Without that key nobody can tell which address a fingerprint was made of, nor whether two
  organizations know the same one. A new master key (`Samen.Kms.Rotation`) leaves the system key as it is, and the fingerprints with it.

  A row without fingerprints says that the record was looked at and holds no address. **A record without a row was not looked at**, and
  then `find/4` answers `{:error, :not_ready}` for the whole organization: "nobody has this address" is known only when every record was.

  ## When it is written

  With the vault: `Samen.Vault.Change` writes the row in the transaction that writes the record, whichever action does it. When the key cannot
  be read, the write fails, as it does when the vault cannot be written. An erasure empties the row (ADR-046 §4.8), and deleting a
  record for good deletes it. An update that writes a row and an erasure of the same record run one after the other: the update holds the
  record's rows in the vault, which the erasure seals first, until it commits. An update that comes second leaves the row empty.

  Records written before the table existed have no row until `backfill/0` ran.
  """

  use Ecto.Schema

  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Samen.Auth.BlindIndex
  alias Samen.Observability.Failure
  alias Samen.Pii.Info
  alias Samen.Pii.Lookup.{Backfill, Value}

  @type t :: %__MODULE__{}

  @typedoc "What a write leaves in the row of one field: the fingerprints, or that the value has to be read again from the written record."
  @type written :: {atom(), [String.t()] | :read_again}

  @typedoc "The organization the fingerprints of a write were made for, and what the write leaves."
  @type prepared :: {String.t() | nil, [written()]}

  @label "samen.pii.lookup.v1"

  # in the family of `pii_vault`: the columns carry no prefix, and the catalog of the app does not list it
  @primary_key false
  schema "pii_lookup" do
    field(:subject_id, :binary_id, primary_key: true)
    field(:field, :string, primary_key: true)
    field(:org_id, :binary_id)
    # nil: looked at, and it holds no address
    field(:fingerprints, {:array, :string})
    field(:updated_at, :utc_datetime_usec)
  end

  @doc """
  The ids of the records of `resource` in the organization that hold `value` in `field`, archived ones included. A value that is no address (or no domain)
  is held by nobody.

    * `{:error, :not_ready}`: some records of the organization were not looked at yet (`backfill/0`);
    * `{:error, :unavailable}`: the key could not be read (reported).

  A read of the database that fails raises.
  """
  @spec find(module(), atom(), String.t(), term()) :: {:ok, [String.t()]} | {:error, :not_ready | :unavailable}
  def find(resource, field, org_id, value) do
    if ready?(resource, field, org_id), do: find_ready(resource, field, org_id, value), else: {:error, :not_ready}
  end

  @doc false
  # `find/4` for a caller that asked `ready?/3` for the same batch.
  @spec find_ready(module(), atom(), String.t(), term()) :: {:ok, [String.t()]} | {:error, :unavailable}
  def find_ready(resource, field, org_id, value) do
    by = by!(resource, field)

    with {:ok, [_ | _] = fingerprints} <- fingerprints(by, org_id, Value.one(by, value)) do
      name = Atom.to_string(field)

      ids =
        from(l in __MODULE__,
          join: r in ^resource,
          on: r.id == l.subject_id,
          where: l.org_id == ^org_id and r.org_id == ^org_id and l.field == ^name and fragment("? @> ?", l.fingerprints, ^fingerprints),
          select: l.subject_id
        )

      {:ok, repo!(resource).all(ids)}
    end
  end

  @doc "Was every record of the organization looked at? One statement."
  @spec ready?(module(), atom(), String.t()) :: boolean()
  def ready?(resource, field, org_id), do: not repo!(resource).exists?(missing_query(resource, field, org_id))

  @doc "How many records of the organization were not looked at yet."
  @spec missing(module(), atom(), String.t()) :: non_neg_integer()
  def missing(resource, field, org_id), do: repo!(resource).aggregate(missing_query(resource, field, org_id), :count)

  @doc """
  How many addresses (or domains) more than one record of the organization holds, records in the archive left out. The caller asks `ready?/3` first: a record that was not
  looked at is not counted.
  """
  @spec shared(module(), atom(), String.t()) :: non_neg_integer()
  def shared(resource, field, org_id) do
    each = from([l, _r] in live(resource, field, org_id), select: %{value: fragment("unnest(?)", l.fingerprints)})
    several = from(v in subquery(each), group_by: v.value, having: count() > 1, select: v.value)
    repo!(resource).aggregate(subquery(several), :count)
  end

  @doc "The ids of the other records of the organization that hold a value this record holds too, records in the archive left out, at most `limit`."
  @spec sharing(module(), atom(), String.t(), String.t(), pos_integer()) :: [String.t()]
  def sharing(resource, field, org_id, record_id, limit) do
    name = Atom.to_string(field)
    own = from(l in __MODULE__, where: l.subject_id == ^record_id and l.org_id == ^org_id and l.field == ^name, select: l.fingerprints)

    case repo!(resource).one(own) do
      [_ | _] = fingerprints ->
        others =
          from([l, _r] in live(resource, field, org_id),
            where: l.subject_id != ^record_id and fragment("? && ?", l.fingerprints, ^fingerprints),
            order_by: l.subject_id,
            limit: ^limit,
            select: l.subject_id
          )

        repo!(resource).all(others)

      _none ->
        []
    end
  end

  @doc """
  Look at every record that is found by an address, in every organization. Run it once in the running app, when the release before has stopped
  (a record it writes gets no row); running it again changes nothing.

  Answers the records by result: `:recorded` (their row is as the record is now), `:unfinished` (the address could not be read; run it again)
  and `:changed` (written or deleted while they were read, by the app, which wrote the row itself).
  """
  @spec backfill() :: Backfill.counts()
  def backfill, do: Backfill.run(resources())

  # -- for the framework ----------------------------------------------------------------------------------------------

  @doc false
  # The resources of the app that are found by an address.
  @spec resources() :: [module()]
  def resources do
    # a module of an old build that is no domain any more has none; the check at the start names it
    for(domain <- Samen.HostDomains.registry(), Spark.Dsl.is?(domain, Ash.Domain), resource <- Ash.Domain.Info.resources(domain), Info.lookups(resource) != [], uniq: true, do: resource)
    |> Enum.uniq_by(&AshPostgres.DataLayer.Info.table/1)
  end

  @doc false
  @spec used?() :: boolean()
  def used?, do: resources() != []

  @doc false
  # What a write that sets `values` (`%{field => {:plaintext, binary} | :cleared | :masked}`) leaves in the row of each field. A field a create
  # does not set holds no address; one an update does not set keeps its row. The organization may be known only once the record is written.
  # An update calls it before the record is written: an erasure takes the vault first and the record after it, and so does this.
  @spec prepare(module(), :create | :update, String.t(), String.t() | nil, %{atom() => {:plaintext, binary()} | :cleared | :masked}) :: {:ok, prepared()} | {:error, :unavailable}
  def prepare(resource, type, subject_id, org_id, values) do
    case made(resource, type, org_id, values) do
      {:ok, {org_id, written}} = made when type == :update ->
        if Enum.any?(written, fn {_name, value} -> value != [] end) and erased?(repo!(resource), subject_id),
          do: {:ok, {org_id, for({name, _value} <- written, do: {name, []})}},
          else: made

      made ->
        made
    end
  end

  # Holds the rows until the transaction ends, so that an erasure begins before this answers or after that.
  defp erased?(repo, subject_id) do
    held = from(v in Samen.Vault.VaultRow, where: v.subject_id == ^subject_id, order_by: v.token, lock: "FOR SHARE", select: v.state)
    "shredded" in repo.all(held)
  end

  defp made(resource, type, org_id, values) do
    Enum.reduce_while(Info.lookups(resource), {:ok, {org_id, []}}, fn %{name: name, by: by}, {:ok, {_org_id, acc}} ->
      made =
        case Map.get(values, name, if(type == :create, do: :cleared)) do
          nil -> :keep
          :cleared -> {:ok, []}
          {:plaintext, plaintext} when is_binary(org_id) -> fingerprints(by, org_id, Value.all(by, plaintext))
          _not_now -> {:ok, :read_again}
        end

      case made do
        :keep -> {:cont, {:ok, {org_id, acc}}}
        {:ok, value} -> {:cont, {:ok, {org_id, [{name, value} | acc]}}}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  # Write what `prepare/4` answered, after the record and in its transaction.
  @spec write(module(), struct(), prepared()) :: :ok | {:error, :unavailable}
  def write(_resource, _record, {_org_id, []}), do: :ok

  def write(resource, record, {org_id, written}) do
    # the record as it is stored: the one an action answers may lack the organization and the field, which are not always selected
    stored = repo!(resource).one!(from(r in resource, where: r.id == ^record.id))

    Enum.reduce_while(written, :ok, fn {name, value}, :ok ->
      again? = value == :read_again or (value != [] and org_id != stored.org_id)

      case if(again?, do: read(resource, name, stored.org_id, [stored])[stored.id], else: {:ok, value}) do
        {:ok, fingerprints} -> {:cont, put(repo!(resource), [row(stored.id, name, stored.org_id, fingerprints)])}
        :unreadable -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  @doc false
  # The fingerprints of the values the records hold now, by id. A value that stays masked is either gone for good (an erased person) or not
  # readable now.
  @spec read(module(), atom(), String.t(), [struct()]) :: %{String.t() => {:ok, [String.t()]} | :unreadable}
  def read(resource, name, org_id, records) do
    by = by!(resource, name)
    repo = repo!(resource)

    for record <- Samen.Api.PiiResolution.resolve(records, resource, %{plane: :tenant}, repo: repo), into: %{} do
      {record.id, read_one(Map.get(record, name), by, org_id, record.id, repo)}
    end
  end

  defp read_one(%Samen.Masked{}, _by, _org_id, id, repo), do: if(Samen.Vault.vault_state(id, repo) == :live, do: :unreadable, else: {:ok, []})

  defp read_one(value, by, org_id, _id, _repo) do
    case fingerprints(by, org_id, Value.all(by, value)) do
      {:ok, fingerprints} -> {:ok, fingerprints}
      {:error, :unavailable} -> :unreadable
    end
  end

  @doc false
  @spec row(String.t(), atom(), String.t(), [String.t()]) :: map()
  def row(id, name, org_id, fingerprints) do
    %{subject_id: id, field: Atom.to_string(name), org_id: org_id, fingerprints: if(fingerprints == [], do: nil, else: fingerprints), updated_at: DateTime.utc_now()}
  end

  @doc false
  @spec put(module(), [map()]) :: :ok
  def put(repo, rows) do
    repo.insert_all(__MODULE__, rows, on_conflict: {:replace, [:org_id, :fingerprints, :updated_at]}, conflict_target: [:subject_id, :field])
    :ok
  end

  @doc false
  # The record is deleted for good.
  @spec forget(module(), String.t()) :: :ok
  def forget(resource, id) do
    repo!(resource).delete_all(from(l in __MODULE__, where: l.subject_id == ^id))
    :ok
  end

  @doc false
  @spec repo!(module()) :: module()
  def repo!(resource), do: AshPostgres.DataLayer.Info.repo(resource, :mutate)

  defp by!(resource, field) do
    case Enum.find(Info.lookups(resource), &(&1.name == field)) do
      %{by: by} -> by
      nil -> raise ArgumentError, "#{inspect(resource)} is not found by #{inspect(field)}: declare `lookup #{inspect(field)}, by: …` in its `pii do` block"
    end
  end

  defp missing_query(resource, field, org_id) do
    by!(resource, field)
    name = Atom.to_string(field)
    looked_at = from(l in __MODULE__, where: l.subject_id == parent_as(:record).id and l.field == ^name, select: 1)
    from(r in resource, as: :record, where: r.org_id == ^org_id and not exists(subquery(looked_at)))
  end

  defp live(resource, field, org_id) do
    by!(resource, field)
    name = Atom.to_string(field)
    query = from(l in __MODULE__, join: r in ^resource, on: r.id == l.subject_id, where: l.org_id == ^org_id and r.org_id == ^org_id and l.field == ^name)
    if Samen.Info.archivable?(resource), do: from([_l, r] in query, where: is_nil(r.archived_at)), else: query
  end

  defp fingerprints(_by, _org_id, []), do: {:ok, []}

  defp fingerprints(by, org_id, values) do
    case BlindIndex.derived_key(@label) do
      {:ok, key} ->
        scope = [Ecto.UUID.dump!(org_id), Atom.to_string(by), 0]
        {:ok, values |> Enum.map(&Base.encode16(:crypto.mac(:hmac, :sha256, key, [scope, &1]))) |> Enum.uniq()}

      {:error, reason} ->
        Failure.report(:pii_lookup_key, org_id, reason)
        {:error, :unavailable}
    end
  end
end
