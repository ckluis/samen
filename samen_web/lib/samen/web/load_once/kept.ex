defmodule Samen.Web.LoadOnce.Kept do
  @moduledoc false
  # What a page read for a request, until its connection takes it (`Samen.Web.LoadOnce`). The answers can hold what a person may read in clear, so
  # they are in the memory of this one process, as they are in the page's own, for ten seconds at most and handed out once; the process
  # shows them in no log, crash report or trace. At most `@most` pages are kept, a page of at most `@page_bytes` and
  # all of them of at most `@all_bytes`: past that a connection reads for itself, as it does when the process is not there. A page that is too large is
  # not sent to the process at all. An answer that was handed out or forgotten leaves the memory of the process at once.
  use GenServer

  @most 500
  @page_bytes 1_000_000
  @all_bytes 64_000_000
  @for_ms 10_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, {Keyword.get(opts, :for_ms, @for_ms), Keyword.get(opts, :all_bytes, @all_bytes)}, name: Keyword.get(opts, :name, __MODULE__))

  @spec put(binary(), [term()], GenServer.server()) :: :ok
  def put(key, reads, server \\ __MODULE__)
  def put(_key, [], _server), do: :ok

  def put(key, reads, server) do
    bytes = bytes(reads)
    if bytes <= @page_bytes, do: GenServer.cast(server, {:put, key, bytes, reads}), else: :ok
  end

  # What the answers take in the memory of a process, and the large texts in them, which stand outside of it.
  defp bytes(reads), do: :erts_debug.flat_size(reads) * :erlang.system_info(:wordsize) + :erlang.external_size(reads)

  @doc "What was kept under `key`, and it is no longer; `[]` when nothing is."
  @spec take(binary(), GenServer.server()) :: [term()]
  def take(key, server \\ __MODULE__) do
    GenServer.call(server, {:take, key}, 1_000)
  catch
    :exit, _reason ->
      # the connection reads for itself
      Samen.Web.Reads.Guard.report(:load_once, nil, :exit)
      []
  end

  @impl true
  def init({for_ms, all_bytes}) do
    Process.flag(:sensitive, true)
    {:ok, %{for_ms: for_ms, all_bytes: all_bytes, kept: %{}}}
  end

  @impl true
  def handle_cast({:put, key, bytes, reads}, %{kept: kept} = state) do
    # a page that is asked for again takes the place of what it had
    others = Map.delete(kept, key)
    held = Enum.sum_by(others, fn {_key, {_timer, bytes, _reads}} -> bytes end)

    if map_size(others) < @most and held + bytes <= state.all_bytes do
      timer = make_ref()
      Process.send_after(self(), {:forget, key, timer}, state.for_ms)
      {:noreply, put_in(state.kept[key], {timer, bytes, reads})}
    else
      {:noreply, %{state | kept: others}, :hibernate}
    end
  end

  @impl true
  def handle_call({:take, key}, _from, state) do
    {found, kept} = Map.pop(state.kept, key)
    if found, do: send(self(), :clear)
    {:reply, if(found, do: elem(found, 2), else: []), %{state | kept: kept}}
  end

  @impl true
  def handle_info({:forget, key, timer}, state) do
    if match?({^timer, _bytes, _reads}, state.kept[key]), do: {:noreply, %{state | kept: Map.delete(state.kept, key)}, :hibernate}, else: {:noreply, state}
  end

  # after the reply, so that the connection does not wait for it
  def handle_info(:clear, state), do: {:noreply, state, :hibernate}

  @impl true
  def format_status(status), do: Map.new(status, fn {part, value} -> {part, if(part in [:state, :message, :log, :reason], do: :not_shown, else: value)} end)
end
