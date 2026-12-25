defmodule Samen.Kms.Binding.Refresher do
  @moduledoc false
  # Keeps the cached binding state of a node current without a probe: every `Samen.Kms.Binding.ttl_ms/0` it reads again the state
  # of each repo it watches (`Samen.Kms.Binding.boot_check!/2` registers the repo of the app), unless that state is final (bound,
  # mismatch, not supported). A node nobody sends `/readyz` to therefore learns that the database was bound to another key store
  # (a one-off command, a restored dump) within one TTL, and from then on refuses the writes that consult the cached state.
  #
  # `notify/1` is the test seam: the process gets `{:binding_refreshed, repo}` after each pass over a repo.
  #
  # Each pass also looks whether the database is still the one on record (`Samen.Kms.Fingerprint.refresh/1`), for a key store that is
  # restored together with it.
  use GenServer

  alias Samen.Kms.Binding

  @doc false
  def start_link(_arg), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Watch `repo` (idempotent). The next pass is one TTL from now."
  @spec watch(module()) :: :ok
  def watch(repo) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:watch, repo})
    :ok
  end

  @doc "Stop watching `repo` and return when no pass over it is running (`Samen.Kms.Binding.reset/1`, tests)."
  @spec unwatch(module()) :: :ok
  def unwatch(repo) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:unwatch, repo}), else: :ok
  end

  @doc "Send `{:binding_refreshed, repo}` to `pid` after every pass over a repo (tests)."
  @spec notify(pid()) :: :ok
  def notify(pid), do: GenServer.call(__MODULE__, {:notify, pid})

  @impl true
  def init(:ok), do: {:ok, %{repos: MapSet.new(), notify: [], timer: nil}}

  @impl true
  def handle_cast({:watch, repo}, state), do: {:noreply, schedule(%{state | repos: MapSet.put(state.repos, repo)})}

  @impl true
  def handle_call({:notify, pid}, _from, state) do
    Process.monitor(pid)
    {:reply, :ok, %{state | notify: [pid | state.notify]}}
  end

  def handle_call({:unwatch, repo}, _from, state), do: {:reply, :ok, %{state | repos: MapSet.delete(state.repos, repo)}}

  @impl true
  # a process that asked to be told and ended is forgotten
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state), do: {:noreply, %{state | notify: List.delete(state.notify, pid)}}

  def handle_info(:pass, state) do
    if MapSet.size(state.repos) > 0, do: Samen.Kms.Fingerprint.refresh()

    for repo <- state.repos do
      if Binding.refresh_due?(repo), do: Binding.refresh(repo)
      for pid <- state.notify, do: send(pid, {:binding_refreshed, repo})
    end

    {:noreply, schedule(%{state | timer: nil})}
  end

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :pass, Binding.ttl_ms())}
  end
end
