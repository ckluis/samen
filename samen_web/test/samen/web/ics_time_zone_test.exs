defmodule Samen.Web.IcsTimeZoneTest do
  @moduledoc "The times of a calendar file: an event that repeats keeps its hour on the clock of its own time zone, and every other time is in UTC."
  use Samen.WebTest.DataCase, async: false

  alias Samen.Scopes.Calendar.Event
  alias Samen.Web.{Ics, Plane}

  setup do
    org = Ash.UUID.generate()
    %{org: org, scope: Plane.scope(Plane.tenant(), org)}
  end

  defp event!(ctx, attrs) do
    base = %{org_id: ctx.org, title: "Standup", starts_at: ~U[2026-10-20 07:00:00.000000Z], ends_at: ~U[2026-10-20 07:15:00.000000Z]}
    Event |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), scope: ctx.scope) |> Ash.create!()
  end

  defp lines(ctx) do
    {:ok, ics} = Ics.export(Event, ctx.scope, repo: Samen.WebTest.Repo)
    String.split(ics, "\r\n")
  end

  @weekly %{"freq" => "weekly", "interval" => 1}

  test "an event that repeats names its zone, and the file describes the zone", ctx do
    event!(ctx, %{recurrence: @weekly, timezone: "Europe/Amsterdam"})
    lines = lines(ctx)

    assert "DTSTART;TZID=Europe/Amsterdam:20261020T090000" in lines
    assert "DTEND;TZID=Europe/Amsterdam:20261020T091500" in lines

    # the clock goes back on 25 October at 3:00, and forward on 28 March at 2:00
    zone = lines |> Enum.drop_while(&(&1 != "BEGIN:VTIMEZONE")) |> Enum.take_while(&(&1 != "END:VTIMEZONE"))
    assert "TZID:Europe/Amsterdam" in zone
    assert part(zone, "DTSTART:20261025T030000") == ["BEGIN:STANDARD", "DTSTART:20261025T030000", "TZOFFSETFROM:+0200", "TZOFFSETTO:+0100", "TZNAME:CET", "END:STANDARD"]
    assert part(zone, "DTSTART:20270328T020000") == ["BEGIN:DAYLIGHT", "DTSTART:20270328T020000", "TZOFFSETFROM:+0100", "TZOFFSETTO:+0200", "TZNAME:CEST", "END:DAYLIGHT"]
    # described before the events, and in force when the first one starts
    assert Enum.find_index(lines, &(&1 == "END:VTIMEZONE")) < Enum.find_index(lines, &(&1 == "BEGIN:VEVENT"))
    assert zone |> Enum.filter(&String.starts_with?(&1, "DTSTART:")) |> Enum.min() < "DTSTART:20261020T090000"
  end

  defp part(zone, start) do
    at = Enum.find_index(zone, &(&1 == start))
    Enum.slice(zone, at - 1, 6)
  end

  test "an event that ends in the second of two equal hours says how long it lasts", ctx do
    # from 2:45 to 2:15, half an hour later
    event!(ctx, %{recurrence: @weekly, timezone: "Europe/Amsterdam", starts_at: ~U[2026-10-25 00:45:00.000000Z], ends_at: ~U[2026-10-25 01:15:00.000000Z]})
    lines = lines(ctx)
    assert "DTSTART;TZID=Europe/Amsterdam:20261025T024500" in lines
    assert "DURATION:PT1800S" in lines
    refute Enum.any?(lines, &String.starts_with?(&1, "DTEND"))
  end

  test "an event that happens once is in UTC, and so is one without a zone or with an unknown one", ctx do
    event!(ctx, %{timezone: "Europe/Amsterdam"})
    event!(ctx, %{recurrence: @weekly})
    event!(ctx, %{recurrence: @weekly, timezone: "Mars/Olympus"})
    lines = lines(ctx)

    assert Enum.count(lines, &(&1 == "DTSTART:20261020T070000Z")) == 3
    refute Enum.any?(lines, &(&1 =~ "TZID"))
  end

  test "an event in a mistyped year is in the file with the others, and its zone is described from 1970 at the earliest", ctx do
    for {start, zone} <- [{~U[0026-10-20 07:00:00.000000Z], "Europe/Amsterdam"}, {~U[9999-10-20 07:00:00.000000Z], "Asia/Tokyo"}],
        do: event!(ctx, %{recurrence: @weekly, timezone: zone, starts_at: start, ends_at: nil})

    lines = lines(ctx)
    assert Enum.count(lines, &(&1 == "BEGIN:VEVENT")) == 2
    assert Enum.any?(lines, &(&1 =~ "DTSTART;TZID=Asia/Tokyo:99991020T"))
    assert lines |> Enum.filter(&String.starts_with?(&1, "DTSTART:")) |> Enum.min() == "DTSTART:19691231T010000"
  end

  test "two events of one zone share its description", ctx do
    for hours <- [0, 2] do
      event!(ctx, %{recurrence: @weekly, timezone: "America/New_York", starts_at: DateTime.add(~U[2026-10-20 07:00:00.000000Z], hours, :hour), ends_at: nil})
    end

    lines = lines(ctx)
    assert Enum.count(lines, &(&1 == "BEGIN:VTIMEZONE")) == 1
    assert "DTSTART;TZID=America/New_York:20261020T030000" in lines
  end
end
