defmodule Samen.TimeZonesTest do
  @moduledoc "The time zone of a process, the rules of the zones, and the configuration (`Samen.TimeZones`)."
  use ExUnit.Case, async: true

  alias Samen.TimeZones

  @amsterdam "Europe/Amsterdam"

  test "a process is in the app's zone until it is told; a zone that is none is the app's too" do
    assert TimeZones.current() == "Etc/UTC"
    TimeZones.put(@amsterdam)
    assert TimeZones.current() == @amsterdam
    assert Task.await(Task.async(&TimeZones.current/0)) == "Etc/UTC"

    for none <- [nil, "", "Mars/Base", "CET+1", 1] do
      TimeZones.put(none)
      assert TimeZones.current() == "Etc/UTC"
    end
  end

  test "a function is asked at the first use, and once" do
    me = self()

    ask = fn ->
      send(me, :asked)
      @amsterdam
    end

    TimeZones.put(ask)
    refute_received :asked
    assert {TimeZones.current(), TimeZones.current()} == {@amsterdam, @amsterdam}
    assert_received :asked
    refute_received :asked
  end

  test "with_zone goes back to the zone before, also after an error" do
    TimeZones.put("Asia/Tokyo")
    assert TimeZones.with_zone(@amsterdam, &TimeZones.current/0) == @amsterdam
    assert_raise RuntimeError, fn -> TimeZones.with_zone(@amsterdam, fn -> raise "no" end) end
    assert TimeZones.current() == "Asia/Tokyo"
  end

  test "resolve answers with the first zone it knows" do
    assert TimeZones.resolve([nil, "Mars/Base", @amsterdam, "Asia/Tokyo"]) == @amsterdam
    assert TimeZones.resolve([nil]) == "Etc/UTC"
  end

  test "a moment is shifted with summer time, and today is the day it is there" do
    assert ~U[2026-07-01 12:00:00Z] |> TimeZones.shift(@amsterdam) |> to_string() == "2026-07-01 14:00:00+02:00 CEST Europe/Amsterdam"
    assert ~N[2026-01-01 12:00:00] |> TimeZones.shift(@amsterdam) |> to_string() == "2026-01-01 13:00:00+01:00 CET Europe/Amsterdam"
    assert TimeZones.today("Asia/Tokyo", ~U[2026-12-26 16:00:00Z]) == ~D[2026-12-27]
    assert TimeZones.today("Etc/UTC", ~U[2026-12-26 16:00:00Z]) == ~D[2026-12-26]
  end

  test "a time on the clock as a moment, on the nights the clock changes too" do
    assert TimeZones.to_utc(~N[2026-07-01 14:00:00], @amsterdam) == ~U[2026-07-01 12:00:00Z]
    # 02:30 does not exist on 29 March, and exists twice on 25 October
    assert TimeZones.to_utc(~N[2026-03-29 02:30:00], @amsterdam) == ~U[2026-03-29 01:00:00Z]
    assert TimeZones.to_utc(~N[2026-10-25 02:30:00], @amsterdam) == ~U[2026-10-25 00:30:00Z]
    assert TimeZones.day_start(~D[2026-07-01], @amsterdam) == ~U[2026-06-30 22:00:00Z]
  end

  test "the stretches of a zone: where each begins, and its difference before and during it" do
    from = ~U[2026-01-01 00:00:00Z]

    assert [%{at: ^from, offset: 3600, summer?: false}, summer, winter] = TimeZones.periods(@amsterdam, from, ~U[2027-01-01 00:00:00Z])
    assert summer == %{at: ~U[2026-03-29 01:00:00Z], before: 3600, offset: 7200, abbreviation: "CEST", summer?: true}
    assert winter == %{at: ~U[2026-10-25 01:00:00Z], before: 7200, offset: 3600, abbreviation: "CET", summer?: false}
    assert [%{offset: 32_400}] = TimeZones.periods("Asia/Tokyo", from, ~U[2036-01-01 00:00:00Z])
  end

  test "the names to choose from are zones, sorted, UTC first, one for each place" do
    ["Etc/UTC" | names] = TimeZones.names()
    assert names == names |> Enum.uniq() |> Enum.sort()
    assert length(names) in 300..500
    assert Enum.all?(names, &TimeZones.known?/1)
    for name <- ["Europe/Amsterdam", "Europe/London", "America/New_York", "Asia/Kolkata", "America/Argentina/Buenos_Aires", "Pacific/Auckland"], do: assert(name in names)
    # the older name of a place is known, and not offered
    assert TimeZones.known?("Asia/Calcutta")
    refute "Asia/Calcutta" in names
  end

  test "a label has the difference from UTC of the moment" do
    assert TimeZones.label("America/New_York", ~U[2026-01-01 00:00:00Z]) == "America/New York (UTC-05:00)"
    assert TimeZones.label("America/New_York", ~U[2026-07-01 00:00:00Z]) == "America/New York (UTC-04:00)"
    assert TimeZones.label("Asia/Kolkata", ~U[2026-07-01 00:00:00Z]) == "Asia/Kolkata (UTC+05:30)"
    assert TimeZones.label("Etc/UTC", ~U[2026-07-01 00:00:00Z]) == "UTC"
  end

  test "a mistake in the configuration stops the boot" do
    assert TimeZones.validate!([]) == :ok
    assert TimeZones.validate!(default: @amsterdam, database: Tz.TimeZoneDatabase) == :ok
    # the text comes out of a call, as a configuration does, so that the compiler has no type for it
    text = Jason.decode!(~s("Europe/Amsterdam"))
    assert_raise ArgumentError, ~r/keyword list/, fn -> TimeZones.validate!(text) end
    assert_raise ArgumentError, ~r/:defualt is not a key/, fn -> TimeZones.validate!(defualt: @amsterdam) end
    assert_raise ArgumentError, ~r/"Mars\/Base" is no zone/, fn -> TimeZones.validate!(default: "Mars/Base") end
    assert_raise ArgumentError, ~r/not a time zone database/, fn -> TimeZones.validate!(database: String) end
  end

  test "Elixir's own database stays what the app made it, and nothing of the package runs" do
    assert Calendar.get_time_zone_database() == Calendar.UTCOnlyTimeZoneDatabase
    refute Enum.any?(Process.registered(), &String.starts_with?(to_string(&1), "Elixir.Tz."))
  end
end
