defmodule Samen.Delivery.LocalSink.Ring do
  @moduledoc """
  The bounded in-memory ring behind `Samen.Delivery.LocalSink`: the newest 50 captured messages (subject, text
  body, HTML body, action link, plus the opaque ids the sink already logs). A supervised process
  (`SamenCore.Application`) owns one named, protected ETS table; every write is a call to that process, and reads
  go to the table directly. Content is never logged and never written to a database, a file or a job row. A
  restart empties the ring.

  The ring holds a copy of what a send carries, so it is a development and test facility. In a production build
  the sink refuses every send (`Samen.Delivery.LocalSink`), so the ring stays empty there.

  Capacity is enforced inside the owner on every write (entry `n` evicts entry `n - 50`) and `list/0` returns at
  most 50 messages. When the owner is not running `put/1` answers `{:error, :unavailable}` and `list/0` is empty.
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
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:put, entry}), else: {:error, :unavailable}
  end

  @doc "The kept messages, newest first (never more than `capacity/0`)."
  @spec list() :: [map()]
  def list do
    if :ets.whereis(@table) == :undefined do
      []
    else
      @table
      |> :ets.select([{{:"$1", :"$2"}, [{:is_integer, :"$1"}], [{{:"$1", :"$2"}}]}])
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.take(@capacity)
      |> Enum.map(&elem(&1, 1))
    end
  end

  @doc "One kept message by its id, or `nil`."
  @spec get(term()) :: map() | nil
  def get(id), do: Enum.find(list(), &(&1.id == id))

  @impl true
  def init(_opts) do
    :ets.new(@table, [:ordered_set, :protected, :named_table, read_concurrency: true])
    {:ok, 0}
  end

  @impl true
  def handle_call({:put, entry}, _from, seq) do
    seq = seq + 1
    :ets.insert(@table, {seq, entry})
    :ets.delete(@table, seq - @capacity)
    {:reply, :ok, seq}
  end
end
