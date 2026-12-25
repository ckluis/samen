defmodule Samen.Kms.Move.Command do
  @moduledoc false
  # The words of `mix samen.kms.import` and `mix samen.kms.export` (`Samen.Kms.Import`, `Samen.Kms.Export`), and their exit codes: 0 when
  # it did what it was asked, 1 when nothing was changed.

  alias Samen.Kms
  alias Samen.Kms.{Binding, Export, FileBacked, Import, Move, Reconcile}

  @doc "Run `task` with `argv`. `opts`: `:repo`, `:app`, `:form`, `:release` as `Samen.Kms.Reconcile.command/4`."
  @spec run(:import | :export, [String.t()], Reconcile.io(), keyword()) :: 0 | 1
  def run(task, argv, io, opts) do
    case OptionParser.parse(argv, strict: [from: :string, to: :string, count: :integer, set: :string, folder_destroyed: :boolean]) do
      {[folder_destroyed: true], ["close"], []} when task == :import ->
        close(io, opts)

      {flags, [], []} ->
        {dirs, rest} = Keyword.split(flags, [:from, :to])

        case {dirs, Enum.sort(rest)} do
          {dirs, []} when length(dirs) < 2 -> move(task, dirs, nil, io, opts)
          {dirs, [count: n, set: set]} when length(dirs) < 2 -> move(task, dirs, {n, set}, io, opts)
          _ -> usage(task, io)
        end

      _ ->
        usage(task, io)
    end
  end

  defp usage(:import, io) do
    io.err.("usage:\n  kms.import [--from DIR]                          (changes nothing, prints the line to run)\n  kms.import [--from DIR] --count N --set DIGEST\n  kms.import close --folder-destroyed")
    1
  end

  defp usage(:export, io) do
    io.err.("usage:\n  kms.export [--to DIR]                          (changes nothing, prints the line to run)\n  kms.export [--to DIR] --count N --set DIGEST")
    1
  end

  defp move(:import, [to: _], _consent, io, _opts), do: usage(:import, io)
  defp move(:export, [from: _], _consent, io, _opts), do: usage(:export, io)

  defp move(:import, dirs, consent, io, opts) do
    case dirs[:from] || FileBacked.configured_key_dir() do
      nil -> error(:import, :no_folder, dirs, io, opts)
      dir -> result(:import, if(consent, do: Import.run!(opts[:repo], dir, consent, opts), else: Import.plan(opts[:repo], dir, opts)), consent, dirs, io, opts)
    end
  end

  defp move(:export, dirs, consent, io, opts) do
    result(:export, if(consent, do: Export.run!(opts[:repo], dirs[:to], consent, opts), else: Export.plan(opts[:repo], dirs[:to])), consent, dirs, io, opts)
  end

  defp close(io, opts) do
    case Import.close!(opts[:repo]) do
      :ok ->
        io.out.("the import is closed: it is on record that the key directory is destroyed, and there is no way back to it. The framework cannot check whether another copy exists")
        io.out.("backups of the key directory still hold its keys until they expire")
        0

      {:error, reason} ->
        error(:import, reason, [], io, opts)
    end
  end

  # ---- what it did, or would do ------------------------------------------------------------------------------------------------

  defp result(task, {:ok, %{changes: changes} = plan}, nil, dirs, io, opts) do
    io.err.(would(task, plan) <> "; every key opens; nothing was changed")
    io.err.("stop the app, then run: " <> line(task, length(changes), Reconcile.digest(changes), dirs, opts))
    1
  end

  defp result(:import, {:ok, done}, _consent, _dirs, io, _opts) do
    io.out.("imported #{done.keys} key(s) and the record of #{done.erased} erased subject(s); every key was read back and is the same")
    io.out.("the database is bound to the managed key store: a release that is configured for the key directory no longer starts in production")
    io.out.("the key directory was not changed. Until it is destroyed it holds the keys of people erased from now on, and their erasure is not complete")
    0
  end

  defp result(:export, {:ok, done}, _consent, _dirs, io, _opts) do
    io.out.("wrote #{done.keys} key(s) and erased #{done.erased} subject(s) in the key directory; every key was read back and is the same")
    io.out.("the database is bound to the key directory: configure Samen.Kms.FileBacked before the app starts")
    io.out.("backups of the database made since the import still hold the wrapped keys until they expire; keep the master keys until then and restore none of them")
    0
  end

  defp result(task, {:error, reason}, _consent, dirs, io, opts), do: error(task, reason, dirs, io, opts)

  defp would(:import, plan), do: "to import: #{plan.keys} key(s) and the record of #{plan.erased} erased subject(s)"
  defp would(:export, plan), do: "to write to the key directory: #{plan.keys} key(s) made and #{plan.erased} subject(s) erased since the import"

  # ---- refusals ------------------------------------------------------------------------------------------------------------------

  defp error(task, {:consent, n, digest}, dirs, io, opts) do
    io.err.("refused: #{n} change(s) computed now (set #{digest}); the count and the set must both match; nothing was changed")
    io.err.("to act on exactly these: " <> line(task, n, digest, dirs, opts))
    1
  end

  defp error(task, reason, _dirs, io, _opts) do
    {text, ids} = why(task, reason)
    io.err.("refused: #{text}; the database was not changed")
    Enum.each(ids, &io.err.("  " <> &1))
    1
  end

  defp why(_, {:damaged, ids}), do: {"#{length(ids)} key(s) or records of an erasure cannot be read or are not the same on both sides", ids}
  defp why(_, {:keys_lost, ids}), do: {"#{length(ids)} subject(s) have live data and no key in the key directory. With the key directory configured, kms.report lists them and kms.accept_lost_keys records them", ids}
  defp why(_, {:erased_here, ids}), do: {"#{length(ids)} subject(s) that this database has on record as erased have a key in the key directory", ids}
  defp why(_, {:not_in_folder, ids}), do: {"#{length(ids)} subject(s) whose key went back to the key directory are not in it", ids}
  defp why(_, {:folder_changed, ids}), do: {"the key directory was used since the import: #{length(ids)} subject(s) in it are not as this database has them", ids}
  defp why(_, reason), do: {plain(reason), []}

  defp plain(:not_the_managed_store), do: "the app is not configured for the managed key store (`config :samen_core, :kms_adapter, Samen.Kms.DatabaseBacked`)"
  defp plain(:app_running), do: "an instance of the app is running on this database. Stop every instance first"
  defp plain(:another_run_in_progress), do: "another key store command is running"
  defp plain(:store_in_use), do: "the managed key store already holds the keys of this database"
  defp plain(:no_folder), do: "no key directory is named: --from DIR, or SAMEN_KMS_KEY_DIR"
  defp plain(:not_bound), do: "this database is not bound to a key store. Bind it to its key directory first, with that store configured (kms.bind)"
  defp plain({:other_folder, database, folder}), do: "it is another key directory: the keys of this database belong to the key store #{Binding.short(database)}, this directory is #{Binding.short(folder)}"
  defp plain(:restored), do: "this database is not the one on record. Apply the erasures made since the backup first (kms.after_restore)"
  defp plain({:no_open_import, :none}), do: "the keys of this database were not imported from a key directory"
  defp plain({:no_open_import, :closed}), do: "the import is closed: its key directory is on record as destroyed"
  defp plain({:no_open_import, :returned}), do: "the keys already went back to the key directory"
  defp plain({:folder_there, dir}), do: "the key directory #{dir} is still there. Destroy it, and its copies, first"
  defp plain({:store_not_healthy, cause}), do: "the key store is not usable (#{Kms.describe_store_status(cause)})"
  defp plain({:blind_index_key_missing, _}), do: "the key directory has no key for the sign-in index this database uses"
  defp plain({:not_written, reason}), do: "a file could not be written to the key directory (#{inspect(reason)}). Files written before it stay, and the next run goes on"
  defp plain({:audit_failed, _}), do: "the audit event could not be written"
  defp plain(cause) when is_atom(cause), do: Kms.describe_store_status(cause)
  defp plain(reason), do: inspect(reason)

  defp line(task, n, digest, dirs, opts) do
    folder = for {flag, dir} <- dirs, arg <- ["--#{flag}", dir], do: arg
    Reconcile.framework_line(task, folder ++ ["--count", to_string(n), "--set", digest], opts)
  end

  @doc "The row of `mix samen.doctor --db`, or `nil` when no import is open."
  @spec doctor(Ecto.Repo.t()) :: String.t() | nil
  def doctor(repo), do: repo |> Move.record() |> Move.describe()
end
