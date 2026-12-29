defmodule Samen.UI.DayNamesTest do
  use ExUnit.Case, async: true

  alias Samen.UI.DayNames

  test "a month and a day have the names of `Calendar`, in English" do
    for month <- 1..12, day = Date.new!(2026, month, 4) do
      assert DayNames.month(day) == Calendar.strftime(day, "%B %Y")
      assert DayNames.short_month(day) == Calendar.strftime(day, "%b %Y")
      assert DayNames.day(day) == Calendar.strftime(day, "%b %-d")
      assert DayNames.date(day) == Calendar.strftime(day, "%b %-d, %Y")
    end

    assert DayNames.weekdays(:monday) == ~w(Mon Tue Wed Thu Fri Sat Sun)
    assert DayNames.weekdays(:sunday) == ~w(Sun Mon Tue Wed Thu Fri Sat)
  end

  test "a moment is the day it is for the reader; a date stays" do
    Samen.TimeZones.put("Asia/Tokyo")
    assert DayNames.day(~U[2026-12-31 23:30:00Z]) == "Jan 1"
    assert DayNames.date(~U[2026-12-31 23:30:00Z]) == "Jan 1, 2027"
    assert DayNames.date(~U[2026-12-31 23:30:00Z], "Etc/UTC") == "Dec 31, 2026"
    assert DayNames.day(~D[2026-12-31]) == "Dec 31"
  end

  test "in another language every name is its translation" do
    Gettext.put_locale(Samen.Web.Gettext, "en_XA")
    assert DayNames.month(~D[2026-07-04]) == "[[July] 2026]"
    assert DayNames.weekdays(:monday) == ~w([Mon] [Tue] [Wed] [Thu] [Fri] [Sat] [Sun])
  end
end
