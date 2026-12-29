defmodule Samen.FormatTest do
  @moduledoc "How a date, a time, a number and an amount are written for a reader (`Samen.Format`)."
  use ExUnit.Case, async: true

  alias Samen.{Format, Languages, TimeZones}

  @at ~U[2026-12-26 23:05:09Z]

  test "English in UTC is the form that sorts" do
    assert Format.datetime(@at) == "2026-12-26 23:05"
    assert Format.datetime(@at, seconds: true, zone_name: true) == "2026-12-26 23:05:09 UTC"
    assert {Format.date(@at), Format.month(@at), Format.time(@at)} == {"2026-12-26", "2026-12", "23:05"}
    assert Format.datetime(~N[2026-12-26 23:05:09]) == "2026-12-26 23:05"
    assert {Format.number(1234.5), Format.number(1_234_567), Format.number(Decimal.new("-1234.50"))} == {"1234.5", "1234567", "-1234.50"}
    assert Format.number(1_234_567.891, group: true, decimals: 2) == "1,234,567.89"
    assert {Format.number(-1234, group: true), Format.number(999, group: true), Format.number(2, decimals: 1)} == {"-1,234", "999", "2.0"}
  end

  test "the zone of the process moves a moment to its own day; a date without a time stays" do
    TimeZones.put("Europe/Amsterdam")
    assert Format.datetime(@at, zone_name: true) == "2026-12-27 00:05 CET"
    assert {Format.date(@at), Format.date(~D[2026-12-26])} == {"2026-12-27", "2026-12-26"}
    assert Format.datetime(@at, zone: "Asia/Tokyo") == "2026-12-27 08:05"
  end

  test "each language has its own form, and an unknown one that of English" do
    forms = for language <- ["nl", "de", "fr", "pt_BR", "sv", "xx"], do: {Format.date(@at, language: language), Format.number(1234.5, language: language, group: true)}

    assert forms == [
             {"26-12-2026", "1.234,5"},
             {"26.12.2026", "1.234,5"},
             {"26/12/2026", "1\u00A0234,5"},
             {"26/12/2026", "1.234,5"},
             {"2026-12-26", "1\u00A0234,5"},
             {"2026-12-26", "1,234.5"}
           ]
  end

  test "every language this module knows has a form in which the day, the month and the year are" do
    for language <- ~w(cs da de es fi fr it ja ko nb nl pl pt ro sv tr uk zh) do
      date = Format.date(~D[2026-11-25], language: language)
      assert Enum.all?(["25", "11", "2026"], &(date =~ &1)), "#{language}: #{date}"
      assert Format.formats(language).decimal != Format.formats(language).group
    end
  end

  test "the language of the process counts" do
    assert Languages.with_language("en", fn -> Format.date(@at) end) == "2026-12-26"
    assert Gettext.with_locale("nl", fn -> Format.date(@at) end) == "26-12-2026"
  end

  test "an amount: English as before, another language with its signs and the code of the currency" do
    amount = Money.new(:USD, "1234.5")
    assert Format.money(amount, language: "en") == Money.to_string!(amount)
    assert Format.money(amount, language: "nl") == "1.234,50\u00A0USD"
    assert Format.money(Money.new(:JPY, "1234"), language: "nl") == "1.234\u00A0JPY"
  end

  test "an amount in cents: the sign before it and no signs between thousands in English, the code of the currency after it elsewhere" do
    assert Format.cents(123_450) == "$1234.50"
    assert Format.cents(-500) == "$-5.00"
    assert Format.cents(123_450, decimals: 0) == "$1235"
    assert Format.cents(1200, currency: "EUR") == "€12.00"
    assert Format.cents(1200, currency: "CHF") == "CHF\u00A012.00"
    assert Format.cents(Money.new!(:GBP, "12.5")) == "£12.50"
    assert Format.cents(123_450, language: "de") == "1.234,50\u00A0USD"
  end

  test "a field of a form shows and reads the clock of the zone" do
    assert Format.input(@at, zone: "Asia/Tokyo") == "2026-12-27T08:05"
    assert Format.parse_input("2026-12-27T08:05", zone: "Asia/Tokyo") == {:ok, ~U[2026-12-26 23:05:00Z]}
    assert Format.parse_input("2026-12-27T08:05:09", zone: "Asia/Tokyo") == {:ok, ~U[2026-12-26 23:05:09Z]}
    assert Format.input(nil) == ""
    for wrong <- ["", "tomorrow", nil, 1], do: assert(Format.parse_input(wrong) == :error)
  end
end
