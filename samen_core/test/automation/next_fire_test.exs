defmodule Samen.Automation.NextFireTest do
  @moduledoc "When a schedule starts next, on the clock of its zone and on the nights that clock changes (`Samen.Automation.NextFire`)."
  use ExUnit.Case, async: true

  alias Samen.Automation.NextFire

  @amsterdam "Europe/Amsterdam"
  @new_york "America/New_York"

  # the starts one after the other, as the scan makes them
  defp starts(cron, zone, now, count), do: now |> Stream.iterate(&NextFire.at(cron, zone, &1)) |> Enum.slice(1, count)

  test "UTC is as the expression says" do
    assert starts("0 9 * * 1", "Etc/UTC", ~U[2026-03-28 00:00:00Z], 2) == [~U[2026-03-30 09:00:00Z], ~U[2026-04-06 09:00:00Z]]
    assert starts("0 * * * *", "Etc/UTC", ~U[2026-03-28 00:10:09.123456Z], 1) == [~U[2026-03-28 01:00:00Z]]
  end

  test "the same local hour in winter and in summer" do
    assert starts("0 9 * * *", @amsterdam, ~U[2026-03-27 12:00:00Z], 3) == [~U[2026-03-28 08:00:00Z], ~U[2026-03-29 07:00:00Z], ~U[2026-03-30 07:00:00Z]]
    # Monday there is still Sunday in UTC
    assert starts("30 0 * * 1", @amsterdam, ~U[2026-07-01 00:00:00Z], 1) == [~U[2026-07-05 22:30:00Z]]
  end

  test "a time that does not exist runs once, right after the gap" do
    assert starts("30 2 * * *", @amsterdam, ~U[2026-03-28 12:00:00Z], 2) == [~U[2026-03-29 01:00:00Z], ~U[2026-03-30 00:30:00Z]]
    assert starts("*/15 2 * * *", @amsterdam, ~U[2026-03-28 12:00:00Z], 2) == [~U[2026-03-29 01:00:00Z], ~U[2026-03-30 00:00:00Z]]
    assert starts("0 2,3 * * *", @amsterdam, ~U[2026-03-28 12:00:00Z], 2) == [~U[2026-03-29 01:00:00Z], ~U[2026-03-30 00:00:00Z]]
  end

  test "a time that exists twice runs once, the first time" do
    assert starts("30 2 * * *", @amsterdam, ~U[2026-10-24 12:00:00Z], 2) == [~U[2026-10-25 00:30:00Z], ~U[2026-10-26 01:30:00Z]]
    assert starts("30 1 * * *", @new_york, ~U[2026-10-31 12:00:00Z], 2) == [~U[2026-11-01 05:30:00Z], ~U[2026-11-02 06:30:00Z]]
    # saved between the two: the first has passed
    assert starts("30 2 * * *", @amsterdam, ~U[2026-10-25 01:10:00Z], 1) == [~U[2026-10-26 01:30:00Z]]
  end

  test "every hour is every real hour, on both nights" do
    hours = fn first, count -> Enum.map(0..(count - 1), &DateTime.add(first, &1, :hour)) end
    assert starts("0 * * * *", @amsterdam, ~U[2026-03-28 22:30:00Z], 6) == hours.(~U[2026-03-28 23:00:00Z], 6)
    assert starts("0 * * * *", @amsterdam, ~U[2026-10-24 22:30:00Z], 6) == hours.(~U[2026-10-24 23:00:00Z], 6)
    assert starts("30 * * * *", @new_york, ~U[2026-11-01 03:40:00Z], 5) == hours.(~U[2026-11-01 04:30:00Z], 5)

    quarters = Enum.map(1..12, &DateTime.add(~U[2026-10-24 23:45:00Z], &1 * 15, :minute))
    assert starts("*/15 * * * *", @amsterdam, ~U[2026-10-24 23:45:00Z], 12) == quarters
  end

  test "a clock that changes by half an hour" do
    # Lord Howe goes back from 02:00 to 01:30 on 5 April and forward from 02:00 to 02:30 on 4 October
    assert starts("0 * * * *", "Australia/Lord_Howe", ~U[2026-04-04 13:30:00Z], 3) == [~U[2026-04-04 14:00:00Z], ~U[2026-04-04 15:30:00Z], ~U[2026-04-04 16:30:00Z]]
    assert starts("15 2 * * *", "Australia/Lord_Howe", ~U[2026-10-03 12:00:00Z], 1) == [~U[2026-10-03 15:30:00Z]]
  end

  test "an expression that cannot be read or never matches has no next time" do
    for cron <- ["nightly", "", nil, "0 25 * * *", "@reboot"], zone <- ["Etc/UTC", @amsterdam], do: assert(NextFire.at(cron, zone, ~U[2026-01-01 00:00:00Z]) == nil)
    # POSITIVE CONTROL
    assert NextFire.at("@daily", @amsterdam, ~U[2026-01-01 00:00:00Z]) == ~U[2026-01-01 23:00:00Z]
  end
end
