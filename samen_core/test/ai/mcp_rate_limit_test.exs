defmodule Samen.AI.Mcp.RateLimitTest do
  @moduledoc "The MCP rate limit: one minute, one key, the configured number; a bad limit stops the boot and a lost counter serves nothing."
  use ExUnit.Case, async: false

  alias Samen.AI.Mcp.RateLimit

  setup do
    before = Application.get_env(:samen_core, Samen.AI.Mcp)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, Samen.AI.Mcp, before), else: Application.delete_env(:samen_core, Samen.AI.Mcp)
    end)

    RateLimit.reset()
  end

  defp limit(n), do: Application.put_env(:samen_core, Samen.AI.Mcp, calls_per_minute: n)

  test "RED: the call over the limit is refused with the seconds left; CONTROL: the calls at it, another key and the next minute are served" do
    limit(3)
    # 10 seconds into a minute
    now = 60 * 1_000_000 + 10

    for _ <- 1..3, do: assert(RateLimit.hit("key-a", now) == :ok)
    assert RateLimit.hit("key-a", now) == {:error, {:rate_limited, 50}}
    assert RateLimit.hit("key-a", now + 49) == {:error, {:rate_limited, 1}}

    assert RateLimit.hit("key-b", now) == :ok
    assert RateLimit.hit("key-a", now + 50) == :ok
  end

  test "RED: a limit outside 1..10,000 raises; CONTROL: the ends of the range and the default are read" do
    for bad <- [0, -1, 10_001, "60", nil, 1.5, :infinity] do
      limit(bad)
      assert_raise ArgumentError, ~r/calls_per_minute/, fn -> RateLimit.validate!() end
    end

    for good <- [1, 10_000] do
      limit(good)
      assert RateLimit.validate!() == good
    end

    Application.delete_env(:samen_core, Samen.AI.Mcp)
    assert RateLimit.validate!() == 60
  end

  test "RED: with a limit outside the range the application does not start; CONTROL: its start function runs the same check" do
    limit(0)
    assert_raise ArgumentError, ~r/calls_per_minute/, fn -> SamenCore.Application.start(:normal, []) end
  end

  test "RED: when the counters are gone the request is not served; CONTROL: they come back with their owner" do
    assert RateLimit.hit("key-c") == :ok
    :ok = Supervisor.terminate_child(SamenCore.Supervisor, RateLimit)

    try do
      assert RateLimit.hit("key-c") == {:error, :unavailable}
    after
      {:ok, _} = Supervisor.restart_child(SamenCore.Supervisor, RateLimit)
    end

    assert RateLimit.hit("key-c") == :ok
  end

  test "the sweep forgets past minutes and keeps the current one" do
    now = System.system_time(:second)
    assert RateLimit.hit("old", now - 600) == :ok
    assert RateLimit.hit("new", now + 60) == :ok
    send(RateLimit, :sweep)
    :sys.get_state(RateLimit)
    buckets = for {{bucket, _window}, _count} <- :ets.tab2list(RateLimit), do: bucket
    assert buckets == ["new"]
  end
end
