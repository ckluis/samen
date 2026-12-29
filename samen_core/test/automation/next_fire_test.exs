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

  # Against the plainest possible reading: look at every minute of the days around a change and ask what the clock shows.
  test "no start is missed and none is made twice, on any night a clock changes" do
    for {zone, from} <- [
          {@amsterdam, ~U[2026-03-27 00:00:00Z]},
          {@amsterdam, ~U[2026-10-23 00:00:00Z]},
          {@new_york, ~U[2026-03-06 00:00:00Z]},
          {@new_york, ~U[2026-10-30 00:00:00Z]},
          {"Australia/Lord_Howe", ~U[2026-04-03 00:00:00Z]},
          {"Australia/Lord_Howe", ~U[2026-10-02 00:00:00Z]},
          # midnight does not exist, or exists twice
          {"America/Santiago", ~U[2026-09-04 00:00:00Z]},
          {"America/Santiago", ~U[2026-04-03 00:00:00Z]},
          {"Asia/Beirut", ~U[2026-03-27 00:00:00Z]},
          {"Asia/Beirut", ~U[2026-10-23 00:00:00Z]},
          {"Africa/Casablanca", ~U[2026-02-13 00:00:00Z]},
          {"Africa/Casablanca", ~U[2026-03-20 00:00:00Z]}
        ],
        cron <- ["0 * * * *", "*/20 * * * *", "45 * * * *", "30 * * * 0", "0 0 * * *", "15 0 * * 0", "30 1 * * *", "*/20 2 * * *", "0 2,3 * * *", "59 23 * * *", "0 0-22 * * *"] do
      to = DateTime.add(from, 4, :day)
      {:ok, expression} = Oban.Cron.Expression.parse(cron)
      minutes = for n <- 1..(4 * 24 * 60), do: DateTime.add(from, n, :minute)

      expected =
        if MapSet.size(expression.hours) == 24,
          do: Enum.filter(minutes, &shows?(expression, Samen.TimeZones.shift(&1, zone))),
          else: named(expression, zone, from, to)

      made = from |> Stream.iterate(&NextFire.at(cron, zone, &1)) |> Stream.drop(1) |> Enum.take_while(&(DateTime.compare(&1, to) != :gt))
      assert {zone, cron, made} == {zone, cron, expected}

      # wherever between two starts the question is asked, the answer is the next one
      for at <- Enum.take_every(minutes, 97), next = Enum.find(expected, &(DateTime.compare(&1, at) == :gt)), do: assert({zone, cron, at, NextFire.at(cron, zone, at)} == {zone, cron, at, next})
    end
  end

  defp shows?(expression, at), do: Oban.Cron.Expression.now?(expression, at |> DateTime.to_naive() |> DateTime.from_naive!("Etc/UTC"))

  # each time the clock is asked to show, at its first moment
  defp named(expression, zone, from, to) do
    first = from |> Samen.TimeZones.shift(zone) |> DateTime.to_date()

    for day <- Date.range(first, Date.add(first, 5)),
        minute <- 0..(24 * 60 - 1),
        wall = NaiveDateTime.add(NaiveDateTime.new!(day, ~T[00:00:00]), minute, :minute),
        shows?(expression, DateTime.from_naive!(wall, "Etc/UTC")),
        at = Samen.TimeZones.to_utc(wall, zone),
        DateTime.compare(at, from) == :gt and DateTime.compare(at, to) != :gt,
        uniq: true,
        do: at
  end

  test "an expression that cannot be read or never matches has no next time" do
    for cron <- ["nightly", "", nil, "0 25 * * *", "@reboot"], zone <- ["Etc/UTC", @amsterdam], do: assert(NextFire.at(cron, zone, ~U[2026-01-01 00:00:00Z]) == nil)
    # POSITIVE CONTROL
    assert NextFire.at("@daily", @amsterdam, ~U[2026-01-01 00:00:00Z]) == ~U[2026-01-01 23:00:00Z]
  end
end
