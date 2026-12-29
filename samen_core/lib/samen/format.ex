defmodule Samen.Format do
  @moduledoc """
  A date, a time, a number or an amount as the reader writes it: in the language and the time zone of the calling process (`Samen.Languages`,
  `Samen.TimeZones`), which a page has before it is rendered. For a mail or a notice, name them: `language:` and `zone:` are the reader's.

      Samen.Format.datetime(invoice.paid_at)                  # "2026-12-26 14:05", in Dutch "26-12-2026 14:05"
      Samen.Format.datetime(run.started_at, zone_name: true)  # "2026-12-26 15:05 CET"
      Samen.Format.date(deal.close_date)                      # a date has no time, and is never shifted
      Samen.Format.number(Decimal.new("1234.5"), group: true) # "1,234.5", in German "1.234,5"

  Use it for what people read. What a program reads stays as it is stored: ISO 8601, in UTC, with a point (exports, the API, logs, the value of a form's field).

  English keeps the form that sorts, `2026-12-26 14:05`. The other languages have the form that is usual there. An app changes one with
  `config :samen_core, Samen.Format, formats: %{"en" => [date: "%m/%d/%Y"]}`; the keys are those of `formats/1`.
  """

  alias Samen.{Languages, TimeZones}

  @type at :: DateTime.t() | NaiveDateTime.t()
  @type formats :: %{date: String.t(), month: String.t(), time: String.t(), decimal: String.t(), group: String.t()}

  # date, month, the sign before the decimals, and the one between thousands
  @table %{
    "en" => {"%Y-%m-%d", "%Y-%m", ".", ","},
    "cs" => {"%d.%m.%Y", "%m.%Y", ",", "\u00A0"},
    "da" => {"%d.%m.%Y", "%m.%Y", ",", "."},
    "de" => {"%d.%m.%Y", "%m.%Y", ",", "."},
    "es" => {"%d/%m/%Y", "%m/%Y", ",", "."},
    "fi" => {"%d.%m.%Y", "%m.%Y", ",", "\u00A0"},
    "fr" => {"%d/%m/%Y", "%m/%Y", ",", "\u00A0"},
    "it" => {"%d/%m/%Y", "%m/%Y", ",", "."},
    "ja" => {"%Y/%m/%d", "%Y/%m", ".", ","},
    "ko" => {"%Y. %m. %d.", "%Y. %m.", ".", ","},
    "nb" => {"%d.%m.%Y", "%m.%Y", ",", "\u00A0"},
    "nl" => {"%d-%m-%Y", "%m-%Y", ",", "."},
    "pl" => {"%d.%m.%Y", "%m.%Y", ",", "\u00A0"},
    "pt" => {"%d/%m/%Y", "%m/%Y", ",", "."},
    "ro" => {"%d.%m.%Y", "%m.%Y", ",", "."},
    "sv" => {"%Y-%m-%d", "%Y-%m", ",", "\u00A0"},
    "tr" => {"%d.%m.%Y", "%m.%Y", ",", "."},
    "uk" => {"%d.%m.%Y", "%m.%Y", ",", "\u00A0"},
    "zh" => {"%Y/%m/%d", "%Y/%m", ".", ","}
  }

  # what stands before an amount in English; another currency has its code there
  @symbols %{"USD" => "$", "EUR" => "€", "GBP" => "£"}

  @doc "The forms of a language: `date`, `month` and `time` as `Calendar.strftime/2` reads them, and the signs `decimal` and `group` of a number."
  @spec formats(Languages.language()) :: formats()
  def formats(language) do
    own = :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:formats, %{})
    base = language |> String.split("_") |> hd()
    {date, month, decimal, group} = @table[base] || @table["en"]
    Map.merge(%{date: date, month: month, time: "%H:%M", decimal: decimal, group: group}, Map.new(own[language] || own[base] || []))
  end

  @doc "A day. A moment is the day it is in the reader's zone; a `Date` is what it is."
  @spec date(Date.t() | at(), keyword()) :: String.t()
  def date(value, opts \\ []), do: value |> day(opts) |> Calendar.strftime(form(opts).date)

  @doc "A month: `\"2026-12\"`."
  @spec month(Date.t() | at(), keyword()) :: String.t()
  def month(value, opts \\ []), do: value |> day(opts) |> Calendar.strftime(form(opts).month)

  @doc "A moment. `seconds: true` shows the seconds and `zone_name: true` the zone's name, such as `UTC` or `CET`."
  @spec datetime(at(), keyword()) :: String.t()
  def datetime(value, opts \\ []) do
    at = shift(value, opts)
    Calendar.strftime(at, form(opts).date) <> " " <> clock(at, opts)
  end

  @doc "The time of a moment. The options are those of `datetime/2`."
  @spec time(at(), keyword()) :: String.t()
  def time(value, opts \\ []), do: value |> shift(opts) |> clock(opts)

  defp clock(at, opts) do
    Calendar.strftime(at, form(opts).time) <> if(opts[:seconds], do: Calendar.strftime(at, ":%S"), else: "") <> if(opts[:zone_name], do: " " <> at.zone_abbr, else: "")
  end

  defp day(%Date{} = day, _opts), do: day
  defp day(at, opts), do: at |> shift(opts) |> DateTime.to_date()

  defp shift(at, opts), do: TimeZones.shift(at, opts[:zone] || TimeZones.current())
  defp form(opts), do: formats(opts[:language] || Languages.current())

  @doc "A number. `group: true` parts the thousands, and `decimals: 2` rounds to so many places and shows them all."
  @spec number(number() | Decimal.t(), keyword()) :: String.t()
  def number(value, opts \\ []) do
    form = form(opts)
    {sign, digits} = value |> digits(opts[:decimals]) |> sign()

    case String.split(digits, ".") do
      [whole] -> sign <> grouped(whole, form, opts)
      [whole, rest] -> sign <> grouped(whole, form, opts) <> form.decimal <> rest
    end
  end

  defp digits(%Decimal{} = value, nil), do: Decimal.to_string(value, :normal)
  defp digits(%Decimal{} = value, decimals), do: value |> Decimal.round(decimals) |> Decimal.to_string(:normal)
  defp digits(value, nil) when is_integer(value), do: Integer.to_string(value)
  defp digits(value, nil) when is_float(value), do: value |> Decimal.from_float() |> digits(nil)
  defp digits(value, decimals) when is_integer(value), do: value |> Decimal.new() |> digits(decimals)
  defp digits(value, decimals) when is_float(value), do: value |> Decimal.from_float() |> digits(decimals)

  defp sign("-" <> digits), do: {"-", digits}
  defp sign(digits), do: {"", digits}

  defp grouped(whole, form, opts), do: if(opts[:group], do: Regex.replace(~r/\B(?=(\d{3})+$)/, whole, form.group), else: whole)

  @doc "An amount of money: `\"$1,234.50\"` in English, and in the other languages the number as they write it and the code of the currency, `\"1.234,50 USD\"`."
  @spec money(Money.t(), keyword()) :: String.t()
  def money(%Money{} = value, opts \\ []) do
    language = opts[:language] || Languages.current()

    if String.starts_with?(language, "en") do
      Money.to_string!(value)
    else
      rounded = Money.round(value)
      number(Money.to_decimal(rounded), language: language, group: true) <> "\u00A0" <> to_string(Money.to_currency_code(value))
    end
  end

  @doc """
  An amount kept in cents, or a `Money`, without the signs between thousands in English: `"$1234.50"`, in German `"1.234,50 USD"`. A number is in dollars, or in
  `currency:`. `decimals: 0` leaves the cents out.
  """
  @spec cents(integer() | Money.t(), keyword()) :: String.t()
  def cents(value, opts \\ [])
  def cents(%Money{} = value, opts), do: value |> Samen.Type.Money.cents() |> cents([currency: to_string(Money.to_currency_code(value))] ++ opts)

  def cents(cents, opts) when is_integer(cents) do
    language = opts[:language] || Languages.current()
    currency = opts[:currency] || "USD"
    decimals = opts[:decimals] || 2
    amount = cents |> Decimal.new() |> Decimal.div(100)

    if String.starts_with?(language, "en"),
      do: Map.get(@symbols, currency, currency <> "\u00A0") <> number(amount, language: language, decimals: decimals),
      else: number(amount, language: language, decimals: decimals, group: true) <> "\u00A0" <> currency
  end

  @doc "A moment as the field `datetime-local` of a form holds it, in the reader's zone: `\"2026-12-26T14:05\"`."
  @spec input(at() | nil, keyword()) :: String.t()
  def input(value, opts \\ [])
  def input(nil, _opts), do: ""
  def input(at, opts), do: at |> shift(opts) |> Calendar.strftime("%Y-%m-%dT%H:%M")

  @doc "What such a field sent, as a moment in UTC (`Samen.TimeZones.to_utc/2`). `:error` for anything else."
  @spec parse_input(term(), keyword()) :: {:ok, DateTime.t()} | :error
  def parse_input(value, opts \\ [])

  def parse_input(value, opts) when is_binary(value) do
    # the browser leaves out the seconds when they are zero
    value = if value =~ ~r/T\d\d:\d\d\z/, do: value <> ":00", else: value

    case NaiveDateTime.from_iso8601(value) do
      {:ok, local} -> {:ok, TimeZones.to_utc(local, opts[:zone] || TimeZones.current())}
      {:error, _} -> :error
    end
  end

  def parse_input(_value, _opts), do: :error
end
