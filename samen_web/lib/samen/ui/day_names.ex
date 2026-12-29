defmodule Samen.UI.DayNames do
  @moduledoc false
  # The names of months and days of the week, in the language of the page. `Samen.Format` writes a date in digits; a calendar, a chart and a timeline have names.
  #
  # A short name has a context of its own in the translations, because a short and a long name can be the same word in one language (`May`) and two in another.
  use Gettext, backend: Samen.Web.Gettext

  @doc "`\"July 2026\"`"
  def month(%{year: year, month: month}), do: gettext("%{month} %{year}", month: long(month), year: year)

  @doc "`\"Jul 2026\"`"
  def short_month(%{year: year, month: month}), do: gettext("%{month} %{year}", month: short(month), year: year)

  @doc "`\"Jul 4\"`. A moment is the day it is in the zone of the page."
  def day(at), do: with(%{month: month, day: day} <- local(at), do: gettext("%{month} %{day}", month: short(month), day: day))

  @doc "`\"Jul 4, 2026\"`. A moment is the day it is in the zone of the page, or in `zone`."
  def date(at, zone \\ Samen.TimeZones.current()),
    do: with(%{year: year, month: month, day: day} <- local(at, zone), do: gettext("%{month} %{day}, %{year}", month: short(month), day: day, year: year))

  defp local(at, zone \\ Samen.TimeZones.current())
  defp local(%Date{} = day, _zone), do: day
  defp local(at, zone), do: Samen.TimeZones.shift(at, zone)

  @doc "The seven short names, from the first day of the week: `:monday` or `:sunday`."
  def weekdays(:monday), do: Enum.map(1..7, &weekday/1)
  def weekdays(_sunday), do: Enum.map([7, 1, 2, 3, 4, 5, 6], &weekday/1)

  defp long(1), do: gettext("January")
  defp long(2), do: gettext("February")
  defp long(3), do: gettext("March")
  defp long(4), do: gettext("April")
  defp long(5), do: gettext("May")
  defp long(6), do: gettext("June")
  defp long(7), do: gettext("July")
  defp long(8), do: gettext("August")
  defp long(9), do: gettext("September")
  defp long(10), do: gettext("October")
  defp long(11), do: gettext("November")
  defp long(12), do: gettext("December")

  defp short(1), do: pgettext("short name of a month", "Jan")
  defp short(2), do: pgettext("short name of a month", "Feb")
  defp short(3), do: pgettext("short name of a month", "Mar")
  defp short(4), do: pgettext("short name of a month", "Apr")
  defp short(5), do: pgettext("short name of a month", "May")
  defp short(6), do: pgettext("short name of a month", "Jun")
  defp short(7), do: pgettext("short name of a month", "Jul")
  defp short(8), do: pgettext("short name of a month", "Aug")
  defp short(9), do: pgettext("short name of a month", "Sep")
  defp short(10), do: pgettext("short name of a month", "Oct")
  defp short(11), do: pgettext("short name of a month", "Nov")
  defp short(12), do: pgettext("short name of a month", "Dec")

  defp weekday(1), do: pgettext("short name of a day", "Mon")
  defp weekday(2), do: pgettext("short name of a day", "Tue")
  defp weekday(3), do: pgettext("short name of a day", "Wed")
  defp weekday(4), do: pgettext("short name of a day", "Thu")
  defp weekday(5), do: pgettext("short name of a day", "Fri")
  defp weekday(6), do: pgettext("short name of a day", "Sat")
  defp weekday(7), do: pgettext("short name of a day", "Sun")
end
