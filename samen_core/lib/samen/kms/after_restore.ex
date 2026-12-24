defmodule Samen.Kms.AfterRestore do
  @moduledoc """
  Apply again, to a database restored from a backup, the erasures made after that backup was taken. Server commands only, like
  the rest of `Samen.Kms.Reconcile` (which hands them over): `mix <app>.kms.after_restore` and `mix <app>.kms.erasure_list`, or
  the `<App>.Release` functions `kms_after_restore/1` and `kms_erasure_list/1`.

  ## What a restore does to an erasure

  With a key store outside the database (`Samen.Kms.FileBacked`) the key of an erased person stays destroyed: their vaulted fields are
  unreadable after a restore, with no command. The managed key store (`Samen.Kms.DatabaseBacked`, ADR-057) is restored with the
  database, so the key of a person erased after the backup is back, and the erasure is known only to a second source. What an erasure clears in the database is as it was when the backup was taken: columns
  registered `non_pii!`, declared custom fields, sign-in blind indexes, file records, derived counts, and the erasure report
  itself. This command runs `Samen.Erasure.shred/2` again for each such person.

  ## Which erasures

    * always: every subject the key store has a tombstone for (`c:Samen.Kms.list_shredded_subjects/0`) and this database has no
      completed erasure of;
    * and those a second source names, because a person with no vaulted data has no key and so no tombstone. One of:
        * `--from-database`: the database that was in use before the restore, its address in the environment variable
          `SAMEN_ERASURES_DATABASE_URL` (never an argument: arguments show in process lists). It is only read;
        * `--from-list FILE`: a file `kms.erasure_list --out FILE` wrote (`Samen.Kms.ErasureList`);
        * `--no-other-source --reason TEXT`: there is none; the reason is in the audit event.

  A subject of the second source counts when its erasure there is later than the last completed one here, so a second run after
  a complete one computes 0. A source bound to another key store than this database is another database and is refused, and so is
  this very database. A reserved subject (`Samen.Kms.reserved_subject?/1`) is never one of them.

  ## Consent, lock, audit

  As `reshred!/4`: it acts only when `--count` and `--set` equal the number and the digest of the set it computes inside the
  run, under the same advisory lock, on a store that is healthy and belongs to this database. Without them it changes nothing,
  prints the set and the exact line, and exits with 1. The lock is held by a transaction on a connection of its own, because an
  erasure commits its own transaction (`Samen.Erasure`). One run acts on at most 1,000 subjects (`:max`) and says when there are
  more.

  Each erasure stands on its own: one that is not completed is reported with its reason and does not stop the others; running
  the command again finds it again. An erasure whose key is already destroyed keeps the original
  attestation; one that the restore brought back is destroyed now and has an attestation of its own. One audit event (`erasures_reapplied`) records how many, which subjects, how many were not completed, and the source.

  A key store that recognises a restored database (`c:Samen.Kms.restore_settled/1`) records this one as the database in use when the
  run left nothing undone, and a production app starts on it again.

  ## What it cannot do

  The link from a person to the AI summaries that cite them is keyed by the destroyed key, so summaries the restore brought back
  cannot be found by person. The erasure report says `unavailable` for them, and the command says so when the database has any.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure
  alias Samen.Kms
  alias Samen.Kms.ErasureList
  alias Samen.Kms.Reconcile
  alias Samen.Kms.StoreWords

  @page_size 500
  @max 1000
  @url_variable "SAMEN_ERASURES_DATABASE_URL"
  @switches [count: :integer, set: :string, from_database: :boolean, from_list: :string, no_other_source: :boolean, reason: :string]

  @typedoc "Where the erasures the key store cannot know are read from."
  @type source :: :database | {:list, Path.t()} | {:none, String.t()}

  @type plan :: %{
          subjects: [String.t()],
          truncated?: boolean(),
          from_store: non_neg_integer() | :unsupported,
          from_source: non_neg_integer(),
          unfinished: [String.t()],
          source_store: :same | :unknown
        }

  @doc "How many subjects the key store has a tombstone for while this database has no completed erasure of them (`:unknown` when the store cannot list them)."
  @spec unrecorded_count(Ecto.Repo.t()) :: non_neg_integer() | :unknown
  def unrecorded_count(repo) do
    case from_store(repo, @page_size) do
      {:ok, ids} -> length(ids)
      {:error, :unsupported} -> :unknown

      {:error, reason} ->
        Samen.Observability.Failure.report(:kms_erased_subjects, nil, reason)
        :unknown
    end
  end

  # Apply again the erasures this database lacks, when `count` and `set` equal the number and the digest of the set computed
  # inside this run.
  #
  # `{:ok, %{count: n, subjects: ids, failed: [{id, reason}], truncated?: boolean, plan: plan, notes: ...}}` when it acted; the
  # errors of `Samen.Kms.Reconcile.reshred!/4` and those of the source, all with nothing changed.
  @doc false
  @spec reapply!(Ecto.Repo.t(), source(), integer(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reapply!(repo, source, count, set, opts \\ []) do
    with {:ok, source} <- check_source(source) do
      locked(repo, fn ->
        with :ok <- Reconcile.usable(repo, opts),
             {:ok, plan} <- plan(repo, source, opts),
             Keyword.get(opts, :on_plan, fn _plan -> :ok end).(plan),
             :ok <- Reconcile.consent(plan.subjects, count, set) do
          erase_all(repo, source, plan, opts)
        end
      end)
    end
  end

  # ---- the set --------------------------------------------------------------------------------------------------

  defp plan(repo, source, opts) do
    page = Keyword.get(opts, :page_size, @page_size)
    max = Keyword.get(opts, :max, @max)

    with {:ok, known} <- read_source(repo, source, opts),
         {:ok, source_store} <- same_store(repo, known),
         {:ok, tombstoned} <- store_side(from_store(repo, page), source) do
      {unfinished, completed} = Enum.split_with(known.entries, &ErasureList.pending?/1)
      named = later_than_here(repo, completed, page)
      all = ((if is_list(tombstoned), do: tombstoned, else: []) ++ named) |> Enum.uniq() |> Enum.sort()

      {:ok,
       %{
         subjects: Enum.take(all, max),
         truncated?: length(all) > max,
         from_store: if(is_list(tombstoned), do: length(tombstoned), else: tombstoned),
         from_source: length(named),
         unfinished: later_than_here(repo, unfinished, page) -- all,
         source_store: source_store
       }}
    end
  end

  # a store that cannot list its tombstones leaves the second source as the only one; with neither there is nothing to go by
  defp store_side({:ok, ids}, _source), do: {:ok, ids}
  defp store_side({:error, :unsupported}, {:none, _reason}), do: {:error, :no_source_at_all}
  defp store_side({:error, :unsupported}, _source), do: {:ok, :unsupported}
  defp store_side({:error, _reason}, _source), do: {:error, {:store_not_healthy, :unavailable}}

  defp from_store(repo, page) do
    adapter = Kms.adapter()

    with true <- is_atom(adapter) and Code.ensure_loaded?(adapter) and function_exported?(adapter, :list_shredded_subjects, 0),
         {:ok, ids} <- adapter.list_shredded_subjects() do
      ids = Enum.reject(ids, &Kms.reserved_subject?/1)
      {:ok, by_page(ids, page, fn chunk -> done = ErasureList.completed_at(repo, chunk); Enum.reject(chunk, &is_map_key(done, &1)) end)}
    else
      false -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  # the subjects of `entries` whose erasure there is later than the last completed one in this database, or which have none here
  defp later_than_here(repo, entries, page) do
    entries
    |> Enum.reject(&Kms.reserved_subject?(&1.subject_id))
    |> by_page(page, fn chunk ->
      done = ErasureList.completed_at(repo, Enum.map(chunk, & &1.subject_id))
      for e <- chunk, later?(e.recorded_at, Map.get(done, e.subject_id)), do: e.subject_id
    end)
  end

  defp later?(_there, nil), do: true
  defp later?(there, here), do: DateTime.compare(there, here) == :gt

  defp by_page(items, page, fun), do: items |> Enum.chunk_every(page) |> Enum.flat_map(fun)

  # ---- the second source ----------------------------------------------------------------------------------------

  defp check_source({:none, reason}) do
    if is_binary(reason) and String.trim(reason) != "" do
      reason = reason |> String.split() |> Enum.join(" ")
      with :ok <- Samen.PiiReasonScan.check(reason, "after_restore reason"), do: {:ok, {:none, reason}}
    else
      {:error, :reason_missing}
    end
  end

  defp check_source(source), do: {:ok, source}

  defp read_source(_repo, {:none, _reason}, _opts), do: {:ok, %{store_id: nil, entries: []}}
  defp read_source(_repo, {:list, path}, _opts), do: ErasureList.read_file(path)

  defp read_source(repo, :database, opts) do
    case Keyword.get(opts, :getenv, &System.get_env/1).(@url_variable) do
      url when is_binary(url) and url != "" -> read_other_database(repo, url)
      _ -> {:error, :source_url_missing}
    end
  end

  # The other database, read through a second connection of the app's own repo module (the same TLS settings), in one read-only
  # transaction. The dynamic repo is put back whatever happens. No error carries the address: it holds a password.
  defp read_other_database(repo, url) do
    with :ok <- valid_url(url),
         {:ok, pid} <- repo.start_link(name: nil, url: url, pool_size: 1, pool: DBConnection.ConnectionPool) do
      previous = repo.put_dynamic_repo(pid)

      try do
        {:ok, answer} =
          repo.transaction(fn ->
            repo.query!("SET TRANSACTION READ ONLY")
            if this_database?(repo), do: {:error, :source_is_this_database}, else: ErasureList.read_database(repo)
          end)

        answer
      rescue
        e in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, {:source_unreadable, reason_of(e)}}
      after
        repo.put_dynamic_repo(previous)
        Supervisor.stop(pid)
      end
    else
      {:error, :source_url_invalid} = invalid -> invalid
      {:error, _reason} -> {:error, {:source_unreadable, "it could not be started"}}
    end
  end

  defp valid_url(url) do
    if is_binary(Ecto.Repo.Supervisor.parse_url(url)[:database]), do: :ok, else: {:error, :source_url_invalid}
  rescue
    # what `parse_url/1` raises for a malformed address or a part of one; its message quotes the address, so it goes nowhere
    _malformed in [Ecto.InvalidURLError, ArgumentError, URI.Error] -> {:error, :source_url_invalid}
  end

  # Advisory locks belong to one database: the lock this run holds is taken on the other connection only if that is the same one.
  defp this_database?(repo),
    do: repo.query!("SELECT pg_try_advisory_xact_lock(hashtext($1))", [Reconcile.lock_key()]).rows == [[false]]

  defp reason_of(%Postgrex.Error{postgres: %{code: code}}), do: "the database answered #{code}"
  defp reason_of(_connection), do: "it could not be reached"

  # A second source that names another key store than the one this database is bound to is another database's.
  defp same_store(repo, %{store_id: theirs}) when is_binary(theirs) do
    case ErasureList.store_id(repo) do
      ^theirs -> {:ok, :same}
      nil -> {:ok, :unknown}
      _other -> {:error, :source_of_another_store}
    end
  end

  defp same_store(_repo, _no_identity), do: {:ok, :unknown}

  # ---- the lock and the erasures --------------------------------------------------------------------------------

  # `Samen.Erasure.shred/2` refuses to run inside a transaction of the repo, so the lock is held by a transaction on a
  # connection of its own. The answer of the work stands whatever becomes of that connection meanwhile: the erasures are
  # committed by then.
  @doc false
  def locked(repo, work) do
    options = repo.config() |> Keyword.drop([:pool, :name, :pool_size, :telemetry_prefix]) |> Keyword.put(:pool_size, 1)
    {:ok, holder} = Postgrex.start_link(options)
    done = make_ref()

    try do
      hold(
        holder,
        fn conn ->
          # a server that ends idle transactions must not end this one while the erasures run
          Postgrex.query!(conn, "SET LOCAL idle_in_transaction_session_timeout = 0", [])

          answer =
            case Postgrex.query!(conn, "SELECT pg_try_advisory_xact_lock(hashtext($1))", [Reconcile.lock_key()]) do
              %{rows: [[true]]} -> work.()
              _ -> {:error, :another_run_in_progress}
            end

          send(self(), {done, answer})
        end,
        done
      )
    after
      GenServer.stop(holder)
    end
  end

  defp hold(holder, fun, done) do
    Postgrex.transaction(holder, fun, timeout: :infinity)
    receive do: ({^done, answer} -> answer)
  rescue
    e in DBConnection.ConnectionError ->
      receive do
        {^done, answer} -> answer
      after
        0 -> reraise e, __STACKTRACE__
      end
  end

  defp erase_all(repo, source, plan, opts) do
    erase =
      [repo: repo, actor_id: "server_command", acknowledge_lost_reference: true, file_specs: file_specs(Keyword.get(opts, :derive, []))]
      |> Keyword.merge(Keyword.get(opts, :erasure, []))

    results =
      for id <- plan.subjects do
        case shred(id, erase) do
          {:ok, %{report: report}} -> {:ok, id, report}
          {:error, reason} -> {:error, id, reason}
        end
      end

    done = for {:ok, id, _report} <- results, do: id
    failed = for {:error, id, reason} <- results, do: {id, reason}
    reports = for {:ok, id, report} <- results, do: {id, report}

    extra = " not_completed=#{length(failed)} source=#{source_name(source)}"

    # the erasures are committed: an audit event that cannot be written is loud, not a reason to hide them
    case Reconcile.audit(repo, "erasures_reapplied", done, extra) do
      {:ok, _} -> :ok
      {:error, reason} -> raise "the erasures of #{length(done)} subject(s) were applied again but the audit event could not be written: #{inspect(reason)}"
    end

    {:ok,
     %{
       count: length(done),
       subjects: done,
       failed: failed,
       on_record: on_record(failed == [] and not plan.truncated?, source, length(done)),
       truncated?: plan.truncated?,
       plan: plan,
       files_left: for({id, report} <- reports, files_left?(report), do: id),
       summaries_unreachable?: Enum.any?(reports, fn {_id, r} -> r.tiers["derived_summaries"]["invalidation"] == "unavailable" end) and summaries?(repo)
     }}
  end

  # The database is on record as the one in use only after a run that left nothing to do. `:none`: the key store keeps no such record.
  defp on_record(false, _source, _n), do: :not_yet

  defp on_record(true, source, n) do
    [kind | _reason] = source |> source_name() |> String.split(" ")
    adapter = Kms.adapter()
    if Kms.answers?(adapter, :restore_settled, 1), do: adapter.restore_settled(%{source: kind, reapplied: n}), else: :none
  end

  # Which stored files belong to a subject: what the app configures, and what an application's start derives from its resources
  # (`Samen.Erasure.install_default_specs/1`), because a server command does not start the application. The app's own entry
  # wins: it can carry a retention hold and the storage. The other erasure arms derive theirs themselves or read the config.
  @doc false
  def file_specs(derive) do
    configured = Application.get_env(:samen_core, :file_erasure_specs, [])
    Enum.uniq_by(configured ++ Erasure.default_specs(derive).file_erasure_specs, &{&1.file_module, &1.subject_field})
  end

  # An erasure that raises (its transaction is rolled back) is one more that is not completed: the people before it are erased
  # and must be in the audit event, and the people after it still have their turn. The message can hold data, so only the kind
  # and the place are kept.
  defp shred(id, opts) do
    Erasure.shred(id, opts)
  rescue
    e in Postgrex.Error -> {:error, {:raised, (e.postgres && e.postgres.code) || :postgres}}
    e -> {:error, {:raised, e.__struct__, place(__STACKTRACE__)}}
  end

  @doc false
  # The nearest framework source line of a stack trace.
  def place(stack) do
    Enum.find_value(stack, "unknown", fn {module, _fun, _arity, at} ->
      if match?("Elixir.Samen." <> _, to_string(module)) and at[:file], do: "#{at[:file]}:#{at[:line]}"
    end)
  end

  # the stored files of the subject the file arm could not remove: the erasure completes and says so in its report only
  defp files_left?(report), do: Enum.any?(report.tiers["file_blobs"], &(&1["errors"] > 0))

  defp summaries?(repo) do
    match?(%{rows: [[true]]}, repo.query!("SELECT to_regclass('ai_agent_fold_source') IS NOT NULL")) and
      repo.exists?(from(f in "ai_agent_fold_source", select: 1))
  end

  defp source_name(:database), do: "database"
  defp source_name({:list, _path}), do: "list"
  defp source_name({:none, reason}), do: "none reason=#{inspect(reason)}"

  # ---- the commands ---------------------------------------------------------------------------------------------

  @doc false
  @spec command(:after_restore | :erasure_list, [String.t()], Reconcile.io(), keyword()) :: 0 | 1
  def command(:erasure_list, argv, io, opts) do
    with {[out: path], [], []} when path != "" <- OptionParser.parse(argv, strict: [out: :string]) do
      case ErasureList.write(opts[:repo], path) do
        {:ok, n} ->
          io.out.("wrote #{n} erasure(s) on record to #{path}: subject ids, outcomes, times and attestation ids")
          0

        {:error, reason} ->
          io.err.("refused: the erasure list could not be written to #{path} (#{list_error(reason)})")
          1
      end
    else
      _ ->
        io.err.("usage: kms.erasure_list --out FILE (a new file)")
        1
    end
  end

  def command(:after_restore, argv, io, opts) do
    with {parsed, [], []} <- OptionParser.parse(argv, strict: @switches),
         {:ok, source} <- source_of(parsed) do
      opts = Keyword.merge(opts, extra_args: source_args(source), on_plan: &print_plan(&1, source, io))
      consent? = Keyword.has_key?(parsed, :count) and Keyword.has_key?(parsed, :set)
      unless consent?, do: io.err.("usage: kms.after_restore #{usage_source(source)} --count N --set DIGEST")

      finish(reapply!(opts[:repo], source, if(consent?, do: parsed[:count], else: -1), parsed[:set] || "", opts), io, opts)
    else
      _ ->
        io.err.("usage: kms.after_restore --from-database | --from-list FILE | --no-other-source --reason TEXT, then --count N --set DIGEST")
        io.err.("--from-database reads the address of the database that was in use before the restore from #{@url_variable}")
        1
    end
  end

  # exactly one source, and a reason only with none
  defp source_of(parsed) do
    case {parsed[:from_database], parsed[:from_list], parsed[:no_other_source], parsed[:reason]} do
      {true, nil, nil, nil} -> {:ok, :database}
      {nil, path, nil, nil} when is_binary(path) and path != "" -> {:ok, {:list, path}}
      {nil, nil, true, reason} -> {:ok, {:none, reason}}
      _ -> :error
    end
  end

  defp source_args(:database), do: ["--from-database"]
  defp source_args({:list, path}), do: ["--from-list", path]
  defp source_args({:none, reason}), do: ["--no-other-source", "--reason", reason || ""]

  defp usage_source({:none, _}), do: "--no-other-source --reason TEXT"
  defp usage_source({:list, _}), do: "--from-list FILE"
  defp usage_source(:database), do: "--from-database"

  defp print_plan(plan, source, io) do
    case plan.from_store do
      :unsupported -> io.out.("key store: cannot list the subjects it has erased; only the other source is read")
      n -> io.out.("key store: #{n} erased subject(s) with no completed erasure in this database")
    end

    case source do
      {:none, _reason} -> io.out.("no other source: " <> StoreWords.of().no_other_source)
      _ -> io.out.("#{source_label(source)}: #{plan.from_source} erasure(s) this database does not hold")
    end

    if plan.source_store == :unknown and not match?({:none, _}, source),
      do: io.out.("#{source_label(source)} and this database do not both name their key store: check that they belong together")

    if plan.unfinished != [] do
      io.out.("erasures started and not finished there, and not in this set; ask for them again: #{length(plan.unfinished)}")
      Enum.each(plan.unfinished, &io.out.("  " <> &1))
    end

    :ok
  end

  defp source_label(:database), do: "the other database"
  defp source_label({:list, _}), do: "the erasure list"

  defp finish({:ok, done}, io, opts) do
    if done.count == 0 and done.failed == [],
      do: io.out.("nothing to do: this database holds every erasure found; the check is in the audit log"),
      else: io.out.("applied the erasure of #{done.count} subject(s) again")

    Enum.each(done.subjects, &io.out.("  " <> &1))

    if done.summaries_unreachable?,
      do: io.out.("AI summaries that cite these subjects cannot be found by subject any more: review the summaries this database holds")

    if done.files_left != [] do
      io.err.("the stored files of #{length(done.files_left)} subject(s) could not be removed; see their erasure report and the log, and remove them by hand:")
      Enum.each(done.files_left, &io.err.("  " <> &1))
    end

    if done.failed != [] do
      io.err.("not completed for #{length(done.failed)} subject(s); correct the cause and run the command again:")
      Enum.each(done.failed, fn {id, reason} -> io.err.("  #{id}: #{why(reason, opts)}") end)
    end

    if done.truncated?, do: io.out.("more subjects exist: run the command again")
    case done.on_record do
      :ok -> io.out.("this database is on record as the one in use")
      {:error, _} -> io.err.("this database could not be recorded as the one in use; run the command again")
      _none_or_not_yet -> :ok
    end

    if done.failed == [] and done.files_left == [] and not match?({:error, _}, done.on_record), do: 0, else: 1
  end

  defp finish({:error, reason}, io, opts) do
    case source_error(reason) do
      nil ->
        Reconcile.finish(:after_restore, {:error, reason}, io, opts)

      text ->
        io.err.("refused: #{text}; nothing was changed")
        1
    end
  end

  defp why({:kms_key_missing, n}, opts),
    do: "the key is missing for #{n} live value(s); restore #{StoreWords.of().backed_up}, or record the loss first: " <> Reconcile.command_line(:report, nil, nil, opts)

  defp why(reason, _opts), do: inspect(reason)

  defp source_error(:reason_missing), do: "--no-other-source needs --reason with a text"
  defp source_error({:pii_shaped_reason, shape}), do: "the reason looks like personal data (#{shape}); the audit log keeps it for good"
  defp source_error(:source_url_missing), do: "#{@url_variable} is not set"
  defp source_error(:source_url_invalid), do: "#{@url_variable} is not a database address"
  defp source_error({:source_unreadable, why}), do: "the database #{@url_variable} names could not be read (#{why})"
  defp source_error(:source_is_this_database), do: "#{@url_variable} names this very database (or a kms command is running on the database it names)"
  defp source_error(:source_of_another_store), do: "that source is bound to another key store than this database, so it is not this app's earlier database"
  defp source_error(:no_source_at_all), do: "this key store cannot list the subjects it has erased, so an earlier database or an erasure list is needed"
  defp source_error(:no_erasure_table), do: "the database #{@url_variable} names holds no erasure reports"
  defp source_error({:list_unreadable, _} = reason), do: list_error(reason)
  defp source_error({:list_invalid, _} = reason), do: list_error(reason)
  defp source_error(_other), do: nil

  defp list_error({:list_unreadable, reason}), do: "the erasure list cannot be read: #{:file.format_error(reason)}"
  defp list_error({:list_invalid, why}), do: "the erasure list is not usable: #{why}"
  defp list_error(:no_erasure_table), do: "this database holds no erasure reports"
  defp list_error(reason) when is_atom(reason), do: to_string(:file.format_error(reason))
end
