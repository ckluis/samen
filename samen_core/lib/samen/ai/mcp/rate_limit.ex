defmodule Samen.AI.Mcp.RateLimit do
  @moduledoc """
  The MCP server's rate limit: at most `calls_per_minute` requests for one key in one clock minute.

      config :samen_core, Samen.AI.Mcp, calls_per_minute: 60

  The value is an integer from 1 to 10,000. Any other value stops the boot (`validate!/0`), so a limit that would admit
  everything or nothing is never served. The counters live in an ETS table this supervised process owns, on this
  node: the deployment is one instance per database (ADR-054). A counter that cannot be read refuses the request
  (`{:error, :unavailable}`).

  A request over the limit is counted by telemetry (`[:samen, :mcp, :rate_limited]`), not logged, so a client cannot make
  the log grow. The event carries no key.
  """
  use GenServer

  @table __MODULE__
  @default 60
  @range 1..10_000
  @minute 60

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The configured limit. Raises on a value outside 1..10,000."
  @spec validate!() :: pos_integer()
  def validate! do
    case Application.get_env(:samen_core, Samen.AI.Mcp, []) |> Keyword.get(:calls_per_minute, @default) do
      limit when is_integer(limit) and limit in @range ->
        limit

      other ->
        raise ArgumentError,
              "config :samen_core, Samen.AI.Mcp, calls_per_minute: must be an integer from #{@range.first} to #{@range.last}, got: #{inspect(other)}"
    end
  end

  @doc "Count one request of the key `bucket` at `now` (unix seconds): `:ok`, or the seconds until the next minute."
  @spec hit(term(), integer()) :: :ok | {:error, {:rate_limited, pos_integer()}} | {:error, :unavailable}
  def hit(bucket, now \\ System.system_time(:second)) do
    window = div(now, @minute)
    count = :ets.update_counter(@table, {bucket, window}, {2, 1}, {{bucket, window}, 0})

    if count > validate!() do
      :telemetry.execute([:samen, :mcp, :rate_limited], %{count: 1}, %{})
      {:error, {:rate_limited, @minute - rem(now, @minute)}}
    else
      :ok
    end
  rescue
    # the table is gone (its owner is restarting): not counted means not served
    ArgumentError -> {:error, :unavailable}
  end

  @doc "Forget every counter (test support)."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    past = div(System.system_time(:second), @minute)
    :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", past}], [true]}])
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :sweep, :timer.seconds(@minute))
end
