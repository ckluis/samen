defmodule Samen.Kms.Rotation do
  @moduledoc """
  Change the master key of the managed key store (ADR-057 §7). Server commands only: `mix samen.kms.rotation`, or on a packaged
  release a function that calls `Samen.Kms.Reconcile.command/4` with `:rotation`. `Samen.Kms.Rotation.Command` is what they print.

  ## The parts

    * `rewrap!/3` wraps every live key again under the current version. Each key is opened, wrapped, opened again and compared
      before it is saved, and saved only when its row is still the one that was read: a person erased meanwhile stays erased. It
      commits key by key, so a run that is stopped leaves every key under one of the two versions, and the next run goes on.
    * `verify/2` opens every live key and changes nothing.
    * `confirm!/5` records what one of the two keepers says about a copy of a master key: `:stored`, shown by opening the
      version's check value with that copy, or `:destroyed`.
    * `retire!/3` records that every copy of a version is destroyed. `obstacles/3` says what stands in the way.

  ## When a version may be retired

  A backup taken before the last key left a version may hold a key wrapped under it, for a person erased since as well as for
  everybody else. Destroying the version makes such a key useless in every copy, and such a backup useless as well. So a version
  is retired when: it is not the current one; no key is wrapped under it; every older version is retired (an older backup may hold
  the same key under an older version); both keepers have shown their copy of every version in use; the declared backup
  retention (`:kms_key_backup_retention_days`) has passed since the last key left it; it is not among the master keys of the app;
  and both keepers have destroyed their copy of it. `before_backups_expire: reason` waives the retention and nothing else, for a
  master key that leaked; the reason is in the audit log.

  **Retired is what people say.** The framework cannot see whether a copy is destroyed, nor whether the two keepers are two
  people in two places. From then on it refuses to start with that version and wraps no key under it.

  Confirmations are asked for the versions people keep. One that a key service holds (`Samen.Kms.Wrapper.kept_by/2`) has no copy; it
  is retired when the service has deleted it. An app may hold versions of both kinds at once and rotate from one to the other.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Kms
  alias Samen.Kms.{AfterRestore, Binding, DatabaseBacked, Fingerprint, Reconcile, StoreHealth, SubjectKeyRow, Wrapper}
  alias Samen.Reveal.Grants

  @page_size 200
  @holders [1, 2]
  @quiet [log: false, telemetry_event: nil]
  @audit_subject "kms:rotation"

  @type obstacle ::
          :unknown_version
          | {:retired, DateTime.t()}
          | :current
          | {:keys_left, non_neg_integer(), non_neg_integer()}
          | :not_rotated
          | {:older_version, String.t()}
          | {:copies_not_shown, String.t(), [1 | 2]}
          | :retention_not_declared
          | {:backups, DateTime.t()}
          | :still_held
          | {:copies_not_destroyed, [1 | 2]}

  # ---- what is there -------------------------------------------------------------------------------------------------------

  @doc """
  The versions, oldest first: `%{version:, created_at:, superseded_at:, retired_at:, people:, own:, last_erased_at:, kept_by:, copies:}`,
  with the number of people and of the app's own keys wrapped under each, who keeps it (`Samen.Kms.Wrapper.kept_by/2`), and what the
  keepers said.
  """
  @spec versions(Ecto.Repo.t()) :: [map()]
  def versions(repo) do
    copies =
      repo.query!("SELECT kms_version, kms_holder, kms_stored_at, kms_destroyed_at FROM kms_key_copy ORDER BY 1, 2").rows
      |> Enum.group_by(&hd/1, fn [_version, holder, stored, destroyed] -> %{holder: holder, stored_at: stored, destroyed_at: destroyed} end)

    sql =
      "SELECT v.kms_version, v.kms_check_value, v.kms_created_at, v.kms_superseded_at, v.kms_retired_at, " <>
        "count(*) FILTER (WHERE k.kms_state = 'active' AND k.kms_subject_id !~ $1), " <>
        "count(*) FILTER (WHERE k.kms_state = 'active' AND k.kms_subject_id ~ $1), max(k.kms_destroyed_at) " <>
        "FROM kms_key_version v LEFT JOIN kms_subject_key k USING (kms_version) GROUP BY 1, 2, 3, 4, 5 ORDER BY v.kms_created_at, v.kms_version"

    for [version, check, created, superseded, retired, people, own, erased] <- repo.query!(sql, [StoreHealth.own_keys()], @quiet).rows do
      %{version: version, created_at: created, superseded_at: superseded, retired_at: retired, people: people, own: own, last_erased_at: erased, kept_by: Wrapper.kept_by(version, check), copies: Map.get(copies, version, [])}
    end
  end

  @doc "The version new keys are wrapped under."
  @spec current() :: {:ok, String.t()} | {:error, atom()}
  def current, do: with({:ok, [current | _]} <- Wrapper.configured().versions(), do: {:ok, current})

  # ---- wrapping again ------------------------------------------------------------------------------------------------------

  @doc """
  Wrap every live key under `to`, which must be the current version. `{:ok, %{rewrapped: n, failed: [{id, cause}], left: n}}`;
  `left` counts the live keys under another version afterwards (a running instance with an older keyring can still make one). When
  none is left, each other version records when its last key left it.

  A key that does not open is reported and does not stop the others. A wrapper that does not answer stops the run:
  `{:error, {:stopped, cause, rewrapped}}`; running it again goes on.
  """
  @spec rewrap!(Ecto.Repo.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def rewrap!(repo, to, opts \\ []) do
    AfterRestore.locked(repo, fn ->
      with :ok <- usable(repo),
           :ok <- current?(to),
           :ok <- known(repo, to) do
        # a version that holds keys, or takes them, has not been left
        repo.query!(
          "UPDATE kms_key_version SET kms_superseded_at = NULL WHERE kms_retired_at IS NULL AND kms_superseded_at IS NOT NULL " <>
            "AND (kms_version = $1 OR kms_version IN (SELECT kms_version FROM kms_subject_key WHERE kms_state = 'active'))",
          [to]
        )

        with {:ok, done} <- rewrap_pages(repo, to, "", %{rewrapped: 0, failed: []}, opts), do: finish(repo, to, done)
      end
    end)
  end

  defp rewrap_pages(repo, to, after_id, done, opts) do
    page = Keyword.get(opts, :page_size, @page_size)

    rows =
      repo.all(
        from(k in SubjectKeyRow, where: k.state == "active" and k.version != ^to and k.subject_id > ^after_id, order_by: k.subject_id, limit: ^page),
        @quiet
      )

    result =
      Enum.reduce_while(rows, done, fn row, done ->
        case rewrap_row(repo, to, row, opts) do
          :ok -> {:cont, %{done | rewrapped: done.rewrapped + 1}}
          :changed_meanwhile -> {:cont, done}
          {:error, cause} when cause in [:decrypt_failed, :unknown_version, :other_bytes] -> {:cont, %{done | failed: [{row.subject_id, cause} | done.failed]}}
          {:error, cause} -> {:halt, {:error, {:stopped, cause, done.rewrapped}}}
        end
      end)

    cond do
      match?({:error, _}, result) -> result
      length(rows) < page -> {:ok, result}
      true -> rewrap_pages(repo, to, List.last(rows).subject_id, result, opts)
    end
  end

  defp rewrap_row(repo, to, row, opts) do
    wrapper = Wrapper.configured()

    with {:ok, dek} <- wrapper.unwrap(row.subject_id, row.version, row.wrapped_key),
         {:ok, ^to, wrapped} <- wrapper.wrap(row.subject_id, dek),
         {:ok, ^dek} <- wrapper.unwrap(row.subject_id, to, wrapped) do
      Keyword.get(opts, :before_save, fn _id -> :ok end).(row.subject_id)

      saved =
        repo.update_all(
          # an erased row has no wrapped key, and no two wraps are the same bytes
          from(k in SubjectKeyRow, where: k.subject_id == ^row.subject_id and k.wrapped_key == ^row.wrapped_key),
          [set: [wrapped_key: wrapped, version: to]],
          @quiet
        )

      if match?({1, _}, saved), do: :ok, else: :changed_meanwhile
    else
      {:error, cause} -> {:error, cause}
      {:ok, _dek} -> {:error, :other_bytes}
      {:ok, _version, _wrapped} -> {:error, :master_key_changed}
    end
  end

  # the versions nothing is wrapped under any more, and the audit event, in one transaction
  defp finish(repo, to, done) do
    transaction(repo, fn ->
      repo.query!(
        "UPDATE kms_key_version v SET kms_superseded_at = now() WHERE kms_version <> $1 AND kms_superseded_at IS NULL AND kms_retired_at IS NULL " <>
          "AND NOT EXISTS (SELECT 1 FROM kms_subject_key k WHERE k.kms_version = v.kms_version AND k.kms_state = 'active')",
        [to]
      )

      left = repo.one!(from(k in SubjectKeyRow, where: k.state == "active" and k.version != ^to, select: count()))
      done = %{done | failed: Enum.reverse(done.failed)}
      with :ok <- audit(repo, "master_key_rotated", "to=#{to} rewrapped=#{done.rewrapped} left=#{left}"), do: {:ok, Map.put(done, :left, left)}
    end)
  end

  @doc """
  Open every live key, read only: `{:ok, %{opened: n, failed: [{id, cause}]}}`, or `{:error, {:stopped, cause, opened}}` when the
  wrapper does not answer.
  """
  @spec verify(Ecto.Repo.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify(repo, opts \\ []) do
    with :ok <- managed(), do: verify_pages(repo, "", %{opened: 0, failed: []}, Keyword.get(opts, :page_size, @page_size))
  end

  defp verify_pages(repo, after_id, done, page) do
    rows = repo.all(from(k in SubjectKeyRow, where: k.state == "active" and k.subject_id > ^after_id, order_by: k.subject_id, limit: ^page), @quiet)

    result =
      Enum.reduce_while(rows, done, fn row, done ->
        case Wrapper.configured().unwrap(row.subject_id, row.version, row.wrapped_key) do
          {:ok, _dek} -> {:cont, %{done | opened: done.opened + 1}}
          {:error, cause} when cause in [:decrypt_failed, :unknown_version] -> {:cont, %{done | failed: [{row.subject_id, cause} | done.failed]}}
          {:error, cause} -> {:halt, {:error, {:stopped, cause, done.opened}}}
        end
      end)

    cond do
      match?({:error, _}, result) -> result
      length(rows) < page -> {:ok, %{result | failed: Enum.reverse(result.failed)}}
      true -> verify_pages(repo, List.last(rows).subject_id, result, page)
    end
  end

  # ---- the keepers' copies -------------------------------------------------------------------------------------------------

  @doc """
  Record what keeper `holder` (1 or 2) says about a copy of `version`.

    * `{:stored, copy}`: `copy` opens the check value of the version, so the keeper has the right key; the copy goes nowhere else.
      The version must be the current one or already in use;
    * `:destroyed`: refused while anything else stands in the way of retiring the version, because a destroyed copy does not
      come back.
  """
  @spec confirm!(Ecto.Repo.t(), String.t(), 1 | 2, {:stored, String.t()} | :destroyed, keyword()) :: :ok | {:error, term()}
  def confirm!(repo, version, holder, what, opts \\ []) when holder in @holders do
    exclusive(repo, fn ->
      with :ok <- copies_kept(repo, version),
           {:ok, opts} <- reason(opts),
           :ok <- may_say(repo, version, what, opts) do
        {column, event} = if what == :destroyed, do: {"kms_destroyed_at", "master_key_copy_destroyed"}, else: {"kms_stored_at", "master_key_copy_shown"}

        repo.query!(
          "INSERT INTO kms_key_copy (kms_version, kms_holder, #{column}) VALUES ($1, $2, now()) ON CONFLICT (kms_version, kms_holder) DO UPDATE SET #{column} = now()",
          [version, holder]
        )

        audit(repo, event, "version=#{version} keeper=#{holder}" <> early(opts))
      end
    end)
  end

  # a version nothing is recorded under yet is asked of the wrapper that holds it, and one that nothing holds is unknown
  defp copies_kept(repo, version) do
    recorded = Enum.find(versions(repo), &(&1.version == version))

    cond do
      recorded == nil and not match?({:ok, ^version}, current()) -> {:error, :unknown_version}
      if(recorded, do: recorded.kept_by, else: Wrapper.kept_by(version)) == :people -> :ok
      true -> {:error, :no_copies_kept}
    end
  end

  defp may_say(repo, version, {:stored, copy}, _opts) do
    # the first look at the current version records its check value
    with {:ok, current} <- current(),
         :ok <- if(version == current, do: known(repo, version), else: :ok),
         do: DatabaseBacked.copy_opens(repo, version, copy)
  end

  defp may_say(repo, version, :destroyed, opts) do
    case obstacles(repo, version, opts) |> Enum.reject(&match?({:copies_not_destroyed, _}, &1)) do
      [] -> :ok
      obstacles -> {:error, {:obstacles, obstacles}}
    end
  end

  # ---- retiring ------------------------------------------------------------------------------------------------------------

  @doc """
  Record that every copy of `version` is destroyed: `{:ok, retired_at}`, or `{:error, {:obstacles, [obstacle]}}` with nothing
  changed. Options: `:before_backups_expire` (a reason), `:now`.
  """
  @spec retire!(Ecto.Repo.t(), String.t(), keyword()) :: {:ok, DateTime.t()} | {:error, term()}
  def retire!(repo, version, opts \\ []) do
    exclusive(repo, fn ->
      # an insert under this version that is being written ends first and is counted; a later one waits and is refused
      repo.query!("SELECT 1 FROM kms_key_version WHERE kms_version = $1 FOR UPDATE", [version])

      with {:ok, opts} <- reason(opts),
           [] <- obstacles(repo, version, opts),
           [[at]] = repo.query!("UPDATE kms_key_version SET kms_retired_at = now() WHERE kms_version = $1 RETURNING kms_retired_at", [version]).rows,
           :ok <- audit(repo, "master_key_retired", "version=#{version}" <> early(opts)) do
        {:ok, at}
      else
        {:error, _} = error -> error
        obstacles -> {:error, {:obstacles, obstacles}}
      end
    end)
  end

  @doc "What stands in the way of retiring `version`, the first thing to do first; `[]` when nothing does. Options as `retire!/3`."
  @spec obstacles(Ecto.Repo.t(), String.t(), keyword()) :: [obstacle()]
  def obstacles(repo, version, opts \\ []) do
    versions = versions(repo)

    case Enum.find(versions, &(&1.version == version)) do
      nil -> [:unknown_version]
      %{retired_at: %DateTime{} = at} -> [{:retired, at}]
      found -> in_the_way(found, versions, opts)
    end
  end

  defp in_the_way(found, versions, opts) do
    {:ok, held} = Wrapper.configured().versions()
    older = versions |> Enum.take_while(&(&1.version != found.version)) |> Enum.reject(& &1.retired_at)

    if hd(held) == found.version do
      [:current]
    else
      List.flatten([
        if(found.people + found.own > 0, do: {:keys_left, found.people, found.own}, else: if(found.superseded_at, do: [], else: :not_rotated)),
        for(v <- older, do: {:older_version, v.version}),
        not_shown(versions, hd(held), found.version),
        backups(found, opts),
        if(found.version in held, do: :still_held, else: []),
        if(found.kept_by == :people, do: not_destroyed(found), else: [])
      ])
    end
  end

  # both keepers have shown their copy of every version in use
  defp not_shown(versions, current, version) do
    for v <- versions, v.kept_by == :people, v.version != version, v.version == current or v.people + v.own > 0, missing = @holders -- for(%{stored_at: %DateTime{}} = c <- v.copies, do: c.holder), missing != [] do
      {:copies_not_shown, v.version, missing}
    end ++ if(Enum.any?(versions, &(&1.version == current)) or Wrapper.kept_by(current) == :service, do: [], else: [{:copies_not_shown, current, @holders}])
  end

  defp not_destroyed(found) do
    case @holders -- for(%{destroyed_at: %DateTime{}} = c <- found.copies, do: c.holder) do
      [] -> []
      missing -> {:copies_not_destroyed, missing}
    end
  end

  # A backup may hold a key under this version until the retention has passed since the last one left it: by the rotation, or by an
  # erasure of a key an older instance made after it.
  defp backups(found, opts) do
    days = Application.get_env(:samen_core, :kms_key_backup_retention_days)

    cond do
      opts[:before_backups_expire] || found.superseded_at == nil -> []
      not (is_integer(days) and days >= 0) -> :retention_not_declared
      true -> until(Enum.max([found.superseded_at, found.last_erased_at || found.superseded_at], DateTime), days, opts)
    end
  end

  defp until(left_at, days, opts) do
    expired_at = DateTime.add(left_at, days * 86_400, :second)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    if DateTime.compare(now, expired_at) == :lt, do: {:backups, expired_at}, else: []
  end

  # ---- the conditions of a write, the lock and the audit log -----------------------------------------------------------------

  defp usable(repo) do
    with :ok <- managed(),
         :ok <- healthy(),
         :ok <- if(match?({:mismatch, _}, Binding.state(repo)), do: {:error, :another_store}, else: :ok) do
      # the erasures a restored database lacks come first: a new wrap of those keys would only spread them
      if match?({:changed, _}, Fingerprint.state(repo)), do: {:error, :restored}, else: :ok
    end
  end

  defp managed, do: if(Kms.adapter() == DatabaseBacked, do: :ok, else: {:error, :not_the_managed_store})
  defp healthy, do: with({:error, cause} <- DatabaseBacked.store_status(), do: {:error, {:store_not_healthy, cause}})

  defp current?(to) do
    case current() do
      {:ok, ^to} -> :ok
      {:ok, current} -> {:error, {:not_current, current}}
      {:error, cause} -> {:error, {:store_not_healthy, cause}}
    end
  end

  defp known(repo, version), do: with({:error, cause} <- DatabaseBacked.known_version(repo, version), do: {:error, {:store_not_healthy, cause}})

  defp exclusive(repo, fun) do
    transaction(repo, fn ->
      case repo.query!("SELECT pg_try_advisory_xact_lock(hashtext($1))", [Reconcile.lock_key()]).rows do
        [[true]] -> with :ok <- managed(), :ok <- healthy(), do: fun.()
        _ -> {:error, :another_run_in_progress}
      end
    end)
  end

  # `:ok` and `{:ok, _}` commit, an error rolls back
  defp transaction(repo, fun) do
    {:ok, answer} =
      repo.transaction(fn ->
        case fun.() do
          {:error, reason} -> repo.rollback({:refused, reason})
          answer -> answer
        end
      end)
      |> case do
        {:error, {:refused, reason}} -> {:ok, {:error, reason}}
        done -> done
      end

    answer
  end

  # the audit log keeps the reason for good
  defp reason(opts) do
    case opts[:before_backups_expire] do
      nil ->
        {:ok, opts}

      text ->
        text = text |> String.split() |> Enum.join(" ")

        cond do
          text == "" -> {:error, :reason_missing}
          true -> with :ok <- Samen.PiiReasonScan.check(text, "rotation reason"), do: {:ok, Keyword.put(opts, :before_backups_expire, text)}
        end
    end
  end

  defp early(opts), do: if(reason = opts[:before_backups_expire], do: " before_backups_expire=#{reason}", else: "")

  defp audit(repo, event, detail) do
    case Grants.write_audit(repo, %{event: event, subject_id: @audit_subject, actor_id: "server_command", detail: detail <> " by=server_command"}, strict: true) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:audit_failed, reason}}
    end
  end
end
