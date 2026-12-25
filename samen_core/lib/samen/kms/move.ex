defmodule Samen.Kms.Move do
  @moduledoc false
  # What the import into the managed key store and the way back share (ADR-057 §8): the conditions under which keys change places, and
  # the record of an import (`kms_store_state.kms_import`).
  #
  # The record holds the identity and the path of the key directory, the time, the two numbers, and later the time the import was
  # closed or taken back. While an import is open, the directory still holds the key of everybody erased since: `copy_outside/2`
  # says so to `Samen.Vault.backup_exposure/2`.

  import Ecto.Query, only: [from: 2]

  alias Samen.Kms
  alias Samen.Kms.{DatabaseBacked, Reconcile, SubjectKeyRow}
  alias Samen.Reveal.Grants
  alias Samen.SingleNode.Lease
  alias Samen.Vault.VaultRow

  @audit_subject "kms:move"
  @store_subject "sys:store"

  @type import_record :: %{String.t() => term()}

  @doc false
  def store_subject, do: @store_subject

  # ---- the conditions --------------------------------------------------------------------------------------------------------

  @doc """
  Run `fun` in one transaction in which nothing else can use a key: no other key store command, no serving app and no write to
  the vault or the key table. `{:error, _}` rolls back. A serving app holds a shared lock for its whole life
  (`Samen.SingleNode.Lease`); taking that lock alone proves that there is none, and one that starts meanwhile waits.
  """
  @spec alone(Ecto.Repo.t(), (-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def alone(repo, fun) do
    {k1, k2} = Lease.key()

    repo.transaction(
      fn ->
        with :ok <- lock(repo, "hashtext($1)", [Reconcile.lock_key()], :another_run_in_progress),
             :ok <- lock(repo, "$1::int, $2::int", [k1, k2], :app_running) do
          repo.query!("LOCK TABLE #{VaultRow.__schema__(:source)}, kms_subject_key IN SHARE ROW EXCLUSIVE MODE")

          case fun.() do
            {:ok, done} -> done
            {:error, reason} -> repo.rollback(reason)
          end
        else
          {:error, reason} -> repo.rollback(reason)
        end
      end,
      timeout: :infinity
    )
  end

  defp lock(repo, key, params, refused) do
    if repo.query!("SELECT pg_try_advisory_xact_lock(#{key})", params).rows == [[true]], do: :ok, else: {:error, refused}
  end

  @doc "`:ok` when the app is configured for the managed store."
  @spec managed() :: :ok | {:error, :not_the_managed_store}
  def managed, do: if(Kms.adapter() == DatabaseBacked, do: :ok, else: {:error, :not_the_managed_store})

  @doc "`:ok` when `consent` names exactly these changes, `{:error, {:consent, n, digest}}` when it names others or none."
  @spec agreed({integer(), String.t()} | nil, [String.t()]) :: :ok | {:error, {:consent, non_neg_integer(), String.t()}}
  def agreed(consent, changes) do
    now = {length(changes), Reconcile.digest(changes)}
    if consent == now, do: :ok, else: {:error, {:consent, elem(now, 0), elem(now, 1)}}
  end

  @doc "The rows of the key table but the store's own, as `%{subject => state}`."
  @spec rows(Ecto.Repo.t()) :: %{String.t() => String.t()}
  def rows(repo), do: repo.all(from(k in SubjectKeyRow, where: k.subject_id != @store_subject, select: {k.subject_id, k.state})) |> Map.new()

  # ---- the record ------------------------------------------------------------------------------------------------------------

  @doc "The last import, or `nil`."
  @spec record(Ecto.Repo.t()) :: import_record() | nil
  def record(repo), do: repo.query!("SELECT kms_import FROM kms_store_state WHERE kms_import IS NOT NULL").rows |> List.flatten() |> List.first()

  @doc "Add `values` to the record; `new?: true` starts another."
  @spec note(Ecto.Repo.t(), import_record(), keyword()) :: :ok
  def note(repo, values, opts \\ []) do
    kept = if opts[:new?], do: "'{}'::jsonb", else: "coalesce(kms_store_state.kms_import, '{}'::jsonb)"

    repo.query!(
      "INSERT INTO kms_store_state (kms_id, kms_import) VALUES (1, $1) ON CONFLICT (kms_id) DO UPDATE " <>
        "SET kms_import = #{kept} || EXCLUDED.kms_import, kms_updated_at = now()",
      [values]
    )

    :ok
  end

  @doc "`:open` until the import is closed or taken back; `:none` without one."
  @spec state(import_record() | nil) :: :none | :open | :closed | :returned
  def state(nil), do: :none
  def state(%{"returned_at" => _}), do: :returned
  def state(%{"closed_at" => _}), do: :closed
  def state(_record), do: :open

  @doc """
  Whether the key directory an import came from still holds, or held, the key of a person erased at `destroyed_at`: `:none` for an
  erasure made before the import, which the directory has on record itself; `:open`; or `{:destroyed, at}`. A person who joined after
  the import was never in the directory and is counted as if they had been.
  """
  @spec copy_outside(Ecto.Repo.t(), DateTime.t()) :: :none | :open | {:destroyed, DateTime.t()}
  def copy_outside(repo, destroyed_at) do
    record = record(repo)

    case state(record) do
      state when state in [:none, :returned] -> :none
      state -> if DateTime.compare(destroyed_at, time(record["at"])) == :lt, do: :none, else: outside(state, record)
    end
  end

  defp outside(:open, _record), do: :open
  defp outside(:closed, record), do: {:destroyed, time(record["closed_at"])}

  defp time(text), do: text |> DateTime.from_iso8601() |> elem(1)

  @doc "The import as one line, or `nil` when there is nothing to say."
  @spec describe(import_record() | nil) :: String.t() | nil
  def describe(record) do
    if state(record) == :open do
      "OPEN since #{String.slice(record["at"], 0, 10)}: the key directory #{record["dir"]} still holds the keys of people erased since. " <>
        "Destroy it when the way back is no longer needed (7 days are enough), then run samen.kms.import close"
    end
  end

  @doc false
  def now, do: DateTime.to_iso8601(DateTime.utc_now())

  @doc false
  def audit(repo, event, detail) do
    case Grants.write_audit(repo, %{event: event, subject_id: @audit_subject, actor_id: "server_command", detail: detail <> " by=server_command"}, strict: true) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:audit_failed, reason}}
    end
  end
end
