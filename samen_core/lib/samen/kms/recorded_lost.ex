defmodule Samen.Kms.RecordedLost do
  @moduledoc """
  The number of subjects whose keys an operator recorded lost, for the places that show it without scanning the vault on
  their own path: `/readyz` (a body line) and the start-up log.

  The count is read by a refresh that runs in a child of `Samen.Kms.TaskSupervisor` (one at a time), with a statement
  timeout and a deadline, never in the process of a probe or of the boot. A probe only reads the cached value
  (`read/1`):

    * `{:ok, n}`: the last refresh answered `n`;
    * `:failed`: the last refresh failed or missed its deadline: the value is unknown, and the probe says so;
    * `:not_read`: no refresh has finished yet (a node that has just started): nothing to show, and the probe asks for one.

  A value older than 60 seconds is served and refreshed again in the background. A slow or failing read never blocks and
  never fails a probe or the boot.

  `opts[:reader]` (or `config :samen_core, :recorded_lost_reader`, a module with `count/2`) is the test seam of the read.
  """

  require Logger

  @ttl_ms 60_000
  @deadline_ms 500
  @statement_ms 400
  @sup Samen.Kms.TaskSupervisor

  @type value :: {:ok, non_neg_integer()} | :failed | :not_read

  @doc "The supervisor child spec of the refresh tasks (at most one runs at a time)."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Supervisor.child_spec({Task.Supervisor, name: @sup, max_children: 1}, id: @sup)

  @doc "The cached value for `repo`; asks for a refresh in the background when there is none or it is old. Never queries."
  @spec read(module()) :: value()
  def read(repo) do
    case :persistent_term.get(key(repo), nil) do
      {read_at, value} ->
        if stale?(read_at), do: refresh_async(repo)
        value

      nil ->
        refresh_async(repo)
        :not_read
    end
  end

  @doc "Refresh in a supervised child and return at once (a refresh already running, or no supervisor, is not an error)."
  @spec refresh_async(module(), keyword()) :: :ok
  def refresh_async(repo, opts \\ []) do
    if Process.whereis(@sup), do: Task.Supervisor.start_child(@sup, fn -> refresh(repo, opts) end)
    :ok
  end

  @doc """
  Read the count now, in a supervised child with a deadline and a statement timeout, and cache the answer. Returns the
  cached value. A read that fails or misses its deadline caches `:failed` and reports it by name (`Samen.Observability.Failure`).
  """
  @spec refresh(module(), keyword()) :: value()
  def refresh(repo, opts \\ []) do
    value = read_with_deadline(repo, opts)
    :persistent_term.put(key(repo), {System.monotonic_time(:millisecond), value})
    value
  end

  @doc "Log the count once, in a supervised child: `N subject keys recorded lost`, never an id; nothing when none."
  @spec log_async(module(), keyword()) :: :ok
  def log_async(repo, opts \\ []) do
    if Process.whereis(@sup) do
      Task.Supervisor.start_child(@sup, fn ->
        case refresh(repo, opts) do
          {:ok, n} when n > 0 -> Logger.warning("[Samen.Kms] #{n} subject keys recorded lost")
          _ -> :ok
        end
      end)
    end

    :ok
  end

  @doc "Forget the cached value of `repo` (tests)."
  @spec reset(module()) :: :ok
  def reset(repo) do
    :persistent_term.erase(key(repo))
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

    case Task.yield(task, @deadline_ms) || Task.shutdown(task, :brutal_kill) do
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

  defp key(repo), do: {__MODULE__, repo}
end
