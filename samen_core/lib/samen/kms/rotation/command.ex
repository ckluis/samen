defmodule Samen.Kms.Rotation.Command do
  @moduledoc false
  # The words of `mix samen.kms.rotation` (`Samen.Kms.Rotation`): what each sub-command prints, and its exit code. 0 when it did
  # what it was asked; 1 when it changed nothing or left something to do, with what stands in the way and the line to run next.

  alias Samen.Kms
  alias Samen.Kms.{Reconcile, Rotation, Wrapper}

  @switches [to: :string, keeper: :integer, stored: :boolean, destroyed: :boolean, every_copy_destroyed: :boolean, before_backups_expire: :boolean, reason: :string]

  @doc "Run the sub-command `argv` names. `opts`: `:repo`, `:app`, `:form`, `:release` as `Samen.Kms.Reconcile.command/4`; `:read_copy`, `:now`."
  @spec run([String.t()], Reconcile.io(), keyword()) :: 0 | 1
  def run(argv, io, opts) do
    case OptionParser.parse(argv, strict: @switches) do
      {flags, words, []} -> sub_command(words, Enum.sort(flags), io, opts)
      _ -> usage(io)
    end
  end

  defp usage(io) do
    io.err.("""
    usage:
      kms.rotation status
      kms.rotation rotate --to k2
      kms.rotation verify
      kms.rotation confirm k2 --keeper 1 --stored       (the keeper's copy, k2:<key>, on standard input)
      kms.rotation confirm k1 --keeper 1 --destroyed
      kms.rotation retire k1 --every-copy-destroyed
    with confirm --destroyed and retire, for a master key that leaked: --before-backups-expire --reason TEXT\
    """)

    1
  end

  # ---- status ----------------------------------------------------------------------------------------------------------------

  defp sub_command(["status"], [], io, opts) do
    repo = opts[:repo]

    case {Kms.adapter(), Rotation.current()} do
      {Kms.DatabaseBacked, {:ok, current}} ->
        io.out.("current master key: #{current}")
        versions = Rotation.versions(repo)
        unless Enum.any?(versions, &(&1.version == current)), do: io.out.("#{current}: no key has been wrapped under it yet")
        Enum.each(versions, &print_version(&1, current, io, opts))
        next_steps(versions, current, io, opts)
        0

      {Kms.DatabaseBacked, {:error, cause}} ->
        refused(io, "the master keys cannot be read (#{Kms.describe_store_status(cause)})")

      _ ->
        error(:not_the_managed_store, io, opts)
    end
  end

  # ---- rotate and verify -----------------------------------------------------------------------------------------------------

  defp sub_command(["rotate"], [], io, opts) do
    with {:ok, current} <- Rotation.current() do
      waiting = for v <- Rotation.versions(opts[:repo]), v.version != current, reduce: 0, do: (n -> n + v.people + v.own)
      io.err.("#{waiting} key(s) are wrapped under another master key than #{current}; nothing was changed")
      io.err.("to wrap them under #{current}: " <> line(["rotate", "--to", current], opts))
      1
    else
      {:error, cause} -> error({:store_not_healthy, cause}, io, opts)
    end
  end

  defp sub_command(["rotate"], [to: to], io, opts) do
    case Rotation.rewrap!(opts[:repo], to, opts) do
      {:ok, done} ->
        io.out.("wrapped #{done.rewrapped} key(s) under #{to}")
        print_failed(done.failed, io)
        lost = length(done.failed)
        if done.left > lost, do: io.err.("#{done.left - lost} key(s) are under another master key again: an instance with an older keyring is running. Stop it, then run the command again")
        if done.left == 0, do: next_steps(Rotation.versions(opts[:repo]), to, io, opts)
        if done.left == 0, do: 0, else: 1

      {:error, {:stopped, cause, n}} ->
        io.err.("stopped: the master keys could not be used (#{cause}). #{n} key(s) were wrapped under #{to}; every key still opens. Run the command again to go on")
        1

      {:error, reason} ->
        error(reason, io, opts)
    end
  end

  defp sub_command(["verify"], [], io, opts) do
    case Rotation.verify(opts[:repo], opts) do
      {:ok, done} ->
        io.out.("opened #{done.opened} key(s)")
        print_failed(done.failed, io)
        if done.failed == [], do: 0, else: 1

      {:error, {:stopped, cause, n}} ->
        io.err.("stopped: the master keys could not be used (#{cause}), after #{n} key(s) had opened")
        1

      {:error, reason} ->
        error(reason, io, opts)
    end
  end

  # ---- the keepers -----------------------------------------------------------------------------------------------------------

  defp sub_command(["confirm", version], [keeper: keeper, stored: true], io, opts) when keeper in [1, 2] do
    copy = Keyword.get(opts, :read_copy, &read_copy/0).()

    case Rotation.confirm!(opts[:repo], version, keeper, {:stored, copy}, opts) do
      :ok ->
        io.out.("keeper #{keeper} holds a copy of #{version} that opens this database's keys")
        next_steps(Rotation.versions(opts[:repo]), elem(Rotation.current(), 1), io, opts)
        0

      {:error, reason} ->
        error(reason, io, opts)
    end
  end

  defp sub_command(["confirm", version], flags, io, opts) do
    with {[keeper], [destroyed: true], early} when keeper in [1, 2] <- split(flags),
         {:ok, engine} <- early(early, opts) do
      case Rotation.confirm!(opts[:repo], version, keeper, :destroyed, engine) do
        :ok ->
          io.out.("keeper #{keeper} destroyed the copy of #{version}")
          say_obstacles(version, Rotation.obstacles(opts[:repo], version, engine), io, opts, early)
          0

        {:error, reason} ->
          error(reason, io, opts, version, early)
      end
    else
      _ -> usage(io)
    end
  end

  # ---- retiring --------------------------------------------------------------------------------------------------------------

  defp sub_command(["retire", version], flags, io, opts) do
    with {[], said, early} when said in [[], [every_copy_destroyed: true]] <- split(flags),
         {:ok, engine} <- early(early, opts) do
      if said == [], do: retire_plan(version, engine, early, io, opts), else: retire(version, engine, early, io, opts)
    else
      _ -> usage(io)
    end
  end

  defp sub_command(_words, _flags, io, _opts), do: usage(io)

  defp retire_plan(version, engine, early, io, opts) do
    if Kms.adapter() == Kms.DatabaseBacked do
      say_obstacles(version, Rotation.obstacles(opts[:repo], version, engine), io, opts, early)
      io.err.("nothing was changed")
      1
    else
      error(:not_the_managed_store, io, opts)
    end
  end

  defp retire(version, engine, early, io, opts) do
    case Rotation.retire!(opts[:repo], version, engine) do
      {:ok, _at} ->
        io.out.("#{version} is retired: it is on record that every copy of it is destroyed. The framework cannot check that. An app that still holds #{version} does not start")
        0

      {:error, reason} ->
        error(reason, io, opts, version, early)
    end
  end

  # {keepers, what is said, the flags of an early retirement}
  defp split(flags) do
    {early, rest} = Keyword.split(flags, [:before_backups_expire, :reason])
    {Keyword.get_values(rest, :keeper), Keyword.delete(rest, :keeper), early}
  end

  defp early([], opts), do: {:ok, opts}
  defp early([before_backups_expire: true, reason: reason], opts), do: {:ok, Keyword.put(opts, :before_backups_expire, reason)}
  defp early(_one_without_the_other, _opts), do: :error

  defp early_args([]), do: []
  defp early_args(early), do: ["--before-backups-expire", "--reason", early[:reason]]

  # The copy never stands in an argument: arguments show in process lists and in the history of a shell.
  defp read_copy do
    case IO.gets(:stdio, "") do
      line when is_binary(line) -> String.trim(line)
      _end_of_input -> ""
    end
  end

  # ---- what it prints --------------------------------------------------------------------------------------------------------

  defp print_version(v, current, io, _opts) do
    state =
      cond do
        v.retired_at -> "retired on #{day(v.retired_at)}"
        v.version == current -> "current"
        v.superseded_at -> "replaced on #{day(v.superseded_at)}"
        true -> "in use beside #{current}"
      end

    io.out.("#{v.version}: #{state}; it wraps the keys of #{v.people} people and #{v.own} of the app's own")

    if v.kept_by == :people do
      for keeper <- [1, 2] do
        copy = Enum.find(v.copies, %{stored_at: nil, destroyed_at: nil}, &(&1.holder == keeper))

        said =
          cond do
            copy.destroyed_at -> "copy destroyed on #{day(copy.destroyed_at)}"
            copy.stored_at -> "copy shown on #{day(copy.stored_at)}"
            true -> "has shown no copy"
          end

        io.out.("  keeper #{keeper}: #{said}")
      end
    end
  end

  # What is to be done next, the oldest version first.
  defp next_steps(versions, current, io, opts) do
    waiting = for v <- versions, v.version != current, v.retired_at == nil, do: v.version

    case waiting do
      [] -> for obstacle <- current_copies(versions, current), do: io.out.("to do: " <> say(obstacle, current, opts, []))
      [oldest | _] -> say_obstacles(oldest, Rotation.obstacles(opts[:repo], oldest, opts), %{io | err: io.out}, opts, [])
    end

    :ok
  end

  defp current_copies(versions, current) do
    shown = for %{version: ^current, copies: copies} <- versions, %{stored_at: %DateTime{}, holder: holder} <- copies, do: holder
    if Wrapper.kept_by(current) == :people and [1, 2] -- shown != [], do: [{:copies_not_shown, current, [1, 2] -- shown}], else: []
  end

  defp say_obstacles(version, [], io, opts, early) do
    destroyed =
      case kept_by(version, opts) do
        :people -> "every copy of it is destroyed, the one in the platform's secret store included"
        :service -> "the key service has deleted it, not while its deletion can still be cancelled"
      end

    io.err.("#{version} can be retired. Only when #{destroyed}: " <> line(["retire", version, "--every-copy-destroyed"] ++ early_args(early), opts))
  end

  defp say_obstacles(version, obstacles, io, opts, early) do
    for obstacle <- obstacles, do: io.err.("before #{version} is retired: " <> say(obstacle, version, opts, early))
  end

  # the app does not hold the version any more, so the store's record says it
  defp kept_by(version, opts), do: Enum.find_value(Rotation.versions(opts[:repo]), :people, &if(&1.version == version, do: &1.kept_by))

  defp say(:unknown_version, version, _opts, _), do: "no key of this database was ever wrapped under #{version}"
  defp say({:retired, at}, _version, _opts, _), do: "it was retired on #{day(at)}"
  defp say(:current, version, _opts, _), do: "#{version} is the current master key. Make a new one and put it first"

  defp say({:keys_left, people, own}, _version, opts, _),
    do: "it wraps the keys of #{people} people and #{own} of the app's own: " <> line(["rotate"], opts)

  defp say(:not_rotated, _version, opts, _), do: "it is not on record when its last key left it: " <> line(["rotate"], opts)
  defp say({:older_version, older}, _version, _opts, _), do: "#{older} is older and is retired first: a backup may hold the same keys under it"

  defp say({:copies_not_shown, version, keepers}, _version, opts, _) do
    "keeper #{Enum.join(keepers, " and keeper ")} has not shown a copy of #{version}. Each keeper runs, and enters the copy they keep: " <>
      line(["confirm", version, "--keeper", to_string(hd(keepers)), "--stored"], opts)
  end

  defp say(:retention_not_declared, _version, _opts, _),
    do: "it is not declared how long backups of the database are kept (config :samen_core, :kms_key_backup_retention_days)"

  defp say({:backups, until}, version, _opts, _),
    do: "backups made before #{version} was replaced may need it until #{day(until)} (#{DateTime.to_iso8601(DateTime.truncate(until, :second))}): without it nobody in them is readable"

  defp say(:still_held, version, _opts, _) do
    case Wrapper.kept_by(version) do
      :people -> "it is among the master keys of this app. Take #{version} out of the variable and out of the platform's secret store, and deploy"
      :service -> "it is among the master keys of this app. Take #{version} out of the keys of the key service this app names, and deploy"
    end
  end

  defp say({:copies_not_destroyed, keepers}, version, opts, early) do
    "keeper #{Enum.join(keepers, " and keeper ")} has not destroyed the copy of #{version}. When this is the only line left, each keeper destroys it and runs: " <>
      line(["confirm", version, "--keeper", to_string(hd(keepers)), "--destroyed"] ++ early_args(early), opts)
  end

  defp print_failed([], _io), do: :ok

  defp print_failed(failed, io) do
    io.err.("#{length(failed)} key(s) do not open:")
    Enum.each(failed, fn {id, cause} -> io.err.("  #{id}: #{cause}") end)
  end

  defp error(reason, io, opts, version \\ nil, early \\ [])

  defp error({:obstacles, obstacles}, io, opts, version, early) do
    say_obstacles(version, obstacles, io, opts, early)
    refused(io, "#{version} cannot be retired yet")
  end

  defp error(reason, io, opts, _version, _early), do: refused(io, why(reason, opts))

  defp refused(io, text) do
    io.err.("refused: #{text}; nothing was changed")
    1
  end

  defp why(:not_the_managed_store, _), do: "only the managed key store (Samen.Kms.DatabaseBacked) changes its master key"
  defp why(:another_store, _), do: "this database is bound to another key store"
  defp why(:restored, opts), do: "this database is not the one on record. Apply the erasures made since the backup first: " <> Reconcile.command_line(:after_restore, nil, nil, opts)
  defp why(:another_run_in_progress, _), do: "another key store command is running"
  defp why({:not_current, current}, _), do: "the current master key is #{current}, the first of the list. Put the new one first and deploy, then rotate"
  defp why({:store_not_healthy, cause}, _), do: "the key store is not usable (#{Kms.describe_store_status(cause)})"
  defp why(:no_copies_kept, _), do: "nobody keeps a copy of a master key that a key service holds"
  defp why(:not_a_copy, _), do: "what was entered is not one entry of that name (a name, a colon and the key)"
  defp why(:decrypt_failed, _), do: "what was entered is another key than the one this database uses under that name"
  defp why(:unknown_version, _), do: "this database has no key under that name"
  defp why(:reason_missing, _), do: "--before-backups-expire needs --reason with a text"
  defp why({:pii_shaped_reason, shape}, _), do: "the reason looks like personal data (#{shape}); the audit log keeps it for good"
  defp why({:audit_failed, _}, _), do: "the audit event could not be written"
  defp why(reason, _), do: inspect(reason)

  # The exact line to run next, in the caller's form (`Samen.Kms.Reconcile.command_line/5` says which there are).
  defp line(args, opts), do: Reconcile.framework_line(:rotation, args, opts)

  defp day(at), do: at |> DateTime.to_date() |> Date.to_iso8601()
end
