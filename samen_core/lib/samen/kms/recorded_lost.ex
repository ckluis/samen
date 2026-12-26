defmodule Samen.Kms.RecordedLost do
  @moduledoc false
  # The number of subjects whose keys an operator recorded lost, for the places that show it without scanning the vault on
  # their own path: `/readyz` (a body line) and the start-up log.
  #
  # The count is read by a refresh that runs in a child of `Samen.Kms.TaskSupervisor` (one at a time), with a statement
  # timeout and a deadline, never in the process of a probe or of the boot. A probe only reads the cached value
  # (`read/1`):
  #
  #   * `{:ok, n}`: the last refresh answered `n`;
  #   * `:failed`: the last refresh failed or missed its deadline: the value is unknown, and the probe says so;
  #   * `:not_read`: no refresh has finished yet (a node that has just started): nothing to show, and the probe asks for one.
  #
  # A value older than 60 seconds is served and refreshed again in the background. The value is held in an `:atomics` array
  # that is put in `:persistent_term` once per repo and mutated in place afterwards (a `:persistent_term.put` per refresh would
  # force a global garbage collection every minute). A slow or failing read never blocks and
  # never fails a probe or the boot.
  #
  # `opts[:reader]` (or `config :samen_core, :recorded_lost_reader`, a module with `recorded_lost_count/2`) and
  # `opts[:deadline_ms]` (or `config :samen_core, :recorded_lost_deadline_ms`, default 500 ms) are the test seams of the read.

  require Logger

  @ttl_ms 60_000
  @deadline_ms 500
  @statement_ms 400
  @sup Samen.Kms.TaskSupervisor

  @type value :: {:ok, non_neg_integer()} | :failed | :not_read

  # Where the value lives: ONE `:atomics` array per repo, put in `:persistent_term` once and never rewritten. A
  # `:persistent_term.put` of a new value forces a global garbage collection of every process, and this value changes every
  # refresh (once a minute, on every node); the atomics array is mutated in place and costs nothing global.
  # Slots: 1 = when it was read (monotonic ms), 2 = the count (-1 = the read failed), 3 = a value is held (0/1),
  # 4 = the start-up log line (0 = not asked for, 1 = asked for, 2 = written).
  @slots 4

  @doc "The supervisor child spec of the refresh tasks (at most one runs at a time)."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Supervisor.child_spec({Task.Supervisor, name: @sup, max_children: 1}, id: @sup)

  @doc "The cached value for `repo`; asks for a refresh in the background when there is none or it is old. Never queries."
  @spec read(module()) :: value()
  def read(repo) do
    cell = cell(repo)

    if :atomics.get(cell, 3) == 1 do
      # the held value is read first: the refresh it may start runs beside this call and must not change what is served
      value = held(cell)
      if stale?(:atomics.get(cell, 1)), do: refresh_async(repo)
      value
    else
      refresh_async(repo)
      :not_read
    end
  end

  defp held(cell) do
    case :atomics.get(cell, 2) do
      -1 -> :failed
      n -> {:ok, n}
    end
  end

  @doc "Refresh in a supervised child and return at once (a refresh already running, or no supervisor, is not an error)."
  @spec refresh_async(module(), keyword()) :: :ok
  def refresh_async(repo, opts \\ []) do
    if Process.whereis(@sup), do: Task.Supervisor.start_child(@sup, fn -> refresh(repo, opts) end)
    :ok
  end

  @doc """
  Read the count now, with a deadline and a statement timeout, and cache the answer. Returns the cached value. A read that
  fails or misses its deadline caches `:failed` and reports it by name (`Samen.Observability.Failure`). The first refresh to
  finish after `log_async/2` asked for the start-up line writes it.
  """
  @spec refresh(module(), keyword()) :: value()
  def refresh(repo, opts \\ []) do
    value = read_with_deadline(repo, opts)
    cell = cell(repo)
    :atomics.put(cell, 2, if(value == :failed, do: -1, else: elem(value, 1)))
    :atomics.put(cell, 1, System.monotonic_time(:millisecond))
    :atomics.put(cell, 3, 1)
    maybe_log(cell, value)
    value
  end

  @doc """
  Ask for the start-up line `N subject keys recorded lost` (never an id; nothing when none), written once, by whichever
  refresh finishes first after this call: this call's own, one a probe started that holds the single slot, or a value
  already cached. The boot does not wait for it.
  """
  @spec log_async(module(), keyword()) :: :ok
  def log_async(repo, opts \\ []) do
    cell = cell(repo)
    :atomics.put(cell, 4, 1)
    refresh_async(repo, opts)
    # a value that is already cached and fresh needs no refresh to be logged
    if :atomics.get(cell, 3) == 1 and not stale?(:atomics.get(cell, 1)), do: maybe_log(cell, held(cell))
    :ok
  end

  defp maybe_log(cell, value) do
    if :atomics.compare_exchange(cell, 4, 1, 2) == :ok do
      case value do
        {:ok, n} when n > 0 -> Logger.warning("[Samen.Kms] #{n} subject keys recorded lost")
        _ -> :ok
      end
    end
  end

  @doc """
  Forget the cached value of `repo` and the start-up line (tests). A refresh that is running is joined first, so its read
  ends before the caller goes on and the value it read is not remembered after the reset.
  """
  @spec reset(module()) :: :ok
  def reset(repo) do
    if Process.whereis(@sup), do: await_idle()
    cell = cell(repo)
    for slot <- 1..@slots, do: :atomics.put(cell, slot, 0)
    :ok
  end

  @doc "Wait until no refresh child is running (tests: a deterministic join, no sleeping)."
  @spec await_idle() :: :ok
  def await_idle do
    for pid <- Task.Supervisor.children(@sup) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    :ok
  end

  # The read runs in a task of the refresh child (itself a child of the supervisor, off any probe or boot path): a hung
  # read is shut down at the deadline and reads as `:failed`, so one slow query never holds the single refresh slot.
  defp read_with_deadline(repo, opts) do
    reader = Keyword.get(opts, :reader) || Application.get_env(:samen_core, :recorded_lost_reader) || Samen.Vault
    deadline = Keyword.get(opts, :deadline_ms) || Application.get_env(:samen_core, :recorded_lost_deadline_ms, @deadline_ms)

    task =
      Task.async(fn ->
        try do
          {:ok, reader.recorded_lost_count(repo, statement_timeout_ms: @statement_ms)}
        rescue
          e -> {:raised, e}
        catch
          kind, reason -> {:raised, {kind, reason}}
        end
      end)

    case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, n}} when is_integer(n) ->
        {:ok, n}

      {:ok, {:raised, reason}} ->
        Samen.Observability.Failure.report(:recorded_lost_keys, nil, reason)
        :failed

      _deadline_or_exit ->
        Samen.Observability.Failure.report(:recorded_lost_keys, nil, :deadline_exceeded)
        :failed
    end
  end

  # a value is stale once it is `@ttl_ms` old
  defp stale?(read_at), do: min(System.monotonic_time(:millisecond) - read_at, @ttl_ms) == @ttl_ms

  # the repo's atomics array, made and put in `:persistent_term` the first time it is asked for (and never again)
  defp cell(repo) do
    key = {__MODULE__, repo}

    case :persistent_term.get(key, nil) do
      nil ->
        cell = :atomics.new(@slots, signed: true)
        :persistent_term.put(key, cell)
        cell

      cell ->
        cell
    end
  end
end
