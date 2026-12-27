defmodule Samen.Delivery.StoppedAddress do
  @moduledoc """
  The addresses an organization writes no marketing or sequence email to, whichever record holds them (ADR-014 §7).

  `Samen.Delivery.Suppression` names a person of the app by id. The same address can stand on another record: a second subscriber, or a
  contact of the CRM who is a subscriber too. Somebody who unsubscribes means the address, so the address itself is stopped here, and the
  last step before the provider (`Samen.Marketing.Email`) refuses an address that is on this list. It holds for one organization.

  ## What is stored

  No address. A row holds a fingerprint: HMAC-SHA256 over the id of the organization and the address, normalized as for a sign-in
  (`Samen.Auth.BlindIndex.normalize/1`), under a key derived from the system key in the key store. Without that key nobody can tell from a
  fingerprint which address it was made of, nor whether two organizations stopped the same one. The row also has the id of the
  person it came from. When that person is erased, their rows are deleted (ADR-046 §4.1), so the address may be written to again if another
  record holds it.

  ## What puts an address here

    * the link to unsubscribe, in an email of a campaign, of a sequence or of a workflow;
    * a complaint, and a bounce that the provider calls permanent (`Samen.Delivery.Deliverability`).

  Every address of the person is stopped. When an address or the key cannot be read at that moment, the person is still unsubscribed
  by id, and a row without a fingerprint says that the addresses are missing: the operator's page of deliverability counts these rows, and
  `Samen.Delivery.StoppedAddress.Worker` tries again. Its failures are failures of a job, like those of every other job.

  ## What takes one off

    * `opted_in/3`, for an app whose form asks for a new, confirmed permission;
    * `Samen.Delivery.Suppression.lift/3`, which an operator uses for one person: the rows that came from that person go as well.

  An import, a new record or an edit does not.
  """

  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  alias Samen.Auth.BlindIndex
  alias Samen.Delivery.StoppedAddress.{Backfill, People, Worker}
  alias Samen.Observability.Failure

  @type t :: %__MODULE__{}

  @typedoc "What `find/4` read: the fingerprints of the person's addresses, or that they could not be read now."
  @type found :: {:ok, [String.t()]} | {:error, :unavailable}

  @label "samen.marketing.stopped_address.v1"

  # abbrev: "dlv", as `Samen.Delivery.Suppression`
  # the database makes the id
  @primary_key {:id, :binary_id, source: :dlv_id}
  schema "dlv_stopped_address" do
    field(:org_id, :binary_id, source: :dlv_org_id)
    field(:person_id, :binary_id, source: :dlv_person_id)
    # empty: the addresses of this person could not be read yet
    field(:fingerprint, :string, source: :dlv_fingerprint)
    field(:inserted_at, :utc_datetime_usec, source: :dlv_inserted_at, autogenerate: {DateTime, :utc_now, []})
  end

  @doc "Is `address` stopped in the organization? A list or a key that cannot be read is `{:error, :unavailable}`, never a no."
  @spec stopped?(module(), String.t(), String.t()) :: {:ok, boolean()} | {:error, :unavailable}
  def stopped?(repo, org_id, address) when is_binary(address) do
    with {:ok, [fingerprint]} <- fingerprints(org_id, [address]) do
      {:ok, repo.exists?(from(s in __MODULE__, where: s.org_id == ^org_id and s.fingerprint == ^fingerprint))}
    end
  rescue
    e ->
      Failure.report(:stopped_address_read, org_id, e)
      {:error, :unavailable}
  end

  @doc """
  The holder of `address` gave the organization a new permission and confirmed it from that address: write to it again. Answers how many
  rows went. The entries of single records on other lists stay; the app changes those of the record it has the permission for.
  """
  @spec opted_in(module(), String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, :unavailable}
  def opted_in(repo, org_id, address) when is_binary(address) do
    with {:ok, [fingerprint]} <- fingerprints(org_id, [address]) do
      {count, _} = repo.delete_all(from(s in __MODULE__, where: s.org_id == ^org_id and s.fingerprint == ^fingerprint))
      {:ok, count}
    end
  rescue
    e ->
      Failure.report_write(:stopped_address_opt_in, org_id, e)
      {:error, :unavailable}
  end

  @doc """
  Stop the addresses of everybody who unsubscribed or complained before this list existed, in every organization. Run it once in the running
  app, after the migration that makes the table; running it again changes nothing. It also tries the persons again whose addresses are
  still missing.

  Bounces of that time are left out: their entries do not say whether they were permanent.

  Answers the persons it read, by result: `:recorded`, `:without_address`, and `:unfinished`, whose addresses could not be read (a job tries
  those again).
  """
  @spec backfill() :: %{recorded: non_neg_integer(), without_address: non_neg_integer(), unfinished: non_neg_integer()}
  def backfill, do: Backfill.run(repo!())

  @doc "How many persons of the organization are unsubscribed while their addresses are still missing here."
  @spec unfinished(module(), String.t()) :: non_neg_integer()
  def unfinished(repo, org_id) do
    if used?(), do: repo.aggregate(from(s in __MODULE__, where: s.org_id == ^org_id and is_nil(s.fingerprint)), :count), else: 0
  end

  # -- for the parts of the framework that stop an address ------------------------------------------------------------

  @doc false
  # Does the app have a scope that writes to people? One that has none keeps no list, and its database may lack the table.
  @spec used?() :: boolean()
  def used?, do: People.mounts() != []

  @doc false
  # Read the addresses of a person before the transaction that calls `stop/5`: a read that fails would end that transaction. `mount` is the
  # Marketing or Outreach mount the email came from, where the caller knows it.
  @spec find(module(), String.t(), String.t(), map() | nil) :: found()
  def find(repo, org_id, person_id, mount \\ nil) do
    with {:ok, addresses} <- People.addresses(repo, org_id, person_id, mount), do: fingerprints(org_id, addresses)
  end

  @doc false
  # Write what `find/4` read, in the caller's transaction.
  @spec stop(module(), String.t(), String.t(), found(), map() | nil) :: :recorded | :without_address | :unfinished
  def stop(repo, org_id, person_id, found, mount \\ nil)

  def stop(repo, org_id, person_id, {:ok, fingerprints}, _mount) do
    for fingerprint <- fingerprints do
      repo.insert!(%__MODULE__{org_id: org_id, person_id: person_id, fingerprint: fingerprint}, on_conflict: :nothing)
    end

    repo.delete_all(from(s in __MODULE__, where: s.org_id == ^org_id and s.person_id == ^person_id and is_nil(s.fingerprint)))
    if fingerprints == [], do: :without_address, else: :recorded
  end

  def stop(repo, org_id, person_id, {:error, :unavailable}, mount) do
    repo.insert!(%__MODULE__{org_id: org_id, person_id: person_id}, on_conflict: :nothing)
    repo.insert!(Worker.job(org_id, person_id, mount))
    :unfinished
  end

  @doc false
  # What the audit entry of an unsubscribe says of the addresses: that they are missing, when they are.
  @spec note(:recorded | :without_address | :unfinished) :: String.t()
  def note(:unfinished), do: " address=unfinished"
  def note(_finished), do: ""

  @doc false
  # An operator took this person off the list of the delivery layer.
  @spec lift(module(), String.t(), String.t()) :: :ok
  def lift(repo, org_id, person_id) do
    if used?(), do: repo.delete_all(from(s in __MODULE__, where: s.org_id == ^org_id and s.person_id == ^person_id))
    :ok
  end

  @doc false
  def repo!, do: Samen.Repo.configured!([:marketing_repo, :non_pii_repo, :reveal_grant_repo, :verify_repo], inspect(__MODULE__))

  defp fingerprints(_org_id, []), do: {:ok, []}

  defp fingerprints(org_id, addresses) do
    case BlindIndex.derived_key(@label) do
      {:ok, key} ->
        organization = Ecto.UUID.dump!(org_id)
        {:ok, addresses |> Enum.map(&Base.encode16(:crypto.mac(:hmac, :sha256, key, [organization, BlindIndex.normalize(&1)]))) |> Enum.uniq()}

      {:error, reason} ->
        Failure.report(:stopped_address_key, org_id, reason)
        {:error, :unavailable}
    end
  end
end
