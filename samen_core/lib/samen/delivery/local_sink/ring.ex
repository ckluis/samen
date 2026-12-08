defmodule Samen.Delivery.LocalSink.Ring do
  @moduledoc """
  The bounded in-memory ring behind `Samen.Delivery.LocalSink`: the newest 50 captured
  messages (subject, text body, HTML body, action link, plus the opaque ids the sink already
  logs). It lives in one named ETS table owned by this process, which `SamenCore.Application`
  supervises, and nowhere else: content is never logged and never written to a database, a
  file or a job row. A restart empties it.

  The ring holds a copy of what a send carries, so it is a development and test facility. A
  production build refuses to start with the sink as its delivery adapter
  (`Samen.Delivery.ProdGuard`), so the ring stays empty there.

  Capacity is enforced on every write: entry `n` evicts entry `n - 50`, so concurrent writers
  keep the table at 50 entries or fewer without a lock.
  """
  use GenServer

  @table :samen_local_sink_ring
  @capacity 50

  @doc "How many messages the ring keeps."
  @spec capacity() :: pos_integer()
  def capacity, do: @capacity

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Keep `entry` (a map with an `:id`), evicting the oldest entry beyond the capacity."
  @spec put(map()) :: :ok | {:error, :unavailable}
  def put(%{id: _} = entry) do
    with :ok <- ensure_started() do
      seq = :ets.update_counter(@table, :seq, 1, {:seq, 0})
      :ets.insert(@table, {seq, entry})
      :ets.delete(@table, seq - @capacity)
      :ok
    end
  end

  @doc "The kept messages, newest first."
  @spec list() :: [map()]
  def list do
    if :ets.whereis(@table) == :undefined do
      []
    else
      @table
      |> :ets.select([{{:"$1", :"$2"}, [{:is_integer, :"$1"}], [{{:"$1", :"$2"}}]}])
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.map(&elem(&1, 1))
    end
  end

  @doc "One kept message by its id, or `nil`."
  @spec get(term()) :: map() | nil
  def get(id), do: Enum.find(list(), &(&1.id == id))

  @impl true
  def init(_opts) do
    :ets.new(@table, [:ordered_set, :public, :named_table, read_concurrency: true])
    {:ok, %{}}
  end

  # Supervised in `SamenCore.Application`; a host that boots without it starts the owner on first write.
  defp ensure_started do
    if :ets.whereis(@table) != :undefined do
      :ok
    else
      case GenServer.start(__MODULE__, []) do
        {:ok, _pid} -> :ok
        _ -> if :ets.whereis(@table) != :undefined, do: :ok, else: {:error, :unavailable}
      end
    end
  end
end
