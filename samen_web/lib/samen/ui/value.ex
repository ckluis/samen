defmodule Samen.UI.Value do
  @moduledoc """
  How one field value reads on a screen: what the screens of `mix samen.gen.resource --live` print for each type of
  `mix samen.gen.field`. A `%Samen.Masked{}` passes through every function untouched, so it renders as `••••`; none of them
  opens a vault value.
  """

  use Gettext, backend: Samen.Web.Gettext

  import Phoenix.Component, only: [sigil_H: 2]

  alias Samen.Masked

  @none "—"

  @doc "Any value as text; a missing one is a dash."
  def show(%Masked{} = masked), do: masked
  def show(value) when value in [nil, ""], do: @none
  def show(true), do: gettext("Yes")
  def show(false), do: gettext("No")
  def show(value) when is_atom(value), do: Samen.UI.Names.words(value)
  def show(%Decimal{} = value), do: Samen.Format.number(value)
  def show(%DateTime{} = value), do: Samen.Format.datetime(value, zone_name: true)
  def show(%Date{} = value), do: Samen.Format.date(value)
  def show(%Money{} = value), do: Samen.Format.money(value)
  def show(value) when is_binary(value) or is_number(value), do: to_string(value)
  def show(_other), do: @none

  @doc "A percentage with its sign."
  def percent(%Decimal{} = value), do: show(value) <> "%"
  def percent(value), do: show(value)

  @doc "A length of time, stored in seconds: `5400` is `1h 30m`."
  def duration(seconds) when is_integer(seconds) and seconds > 0 do
    [{div(seconds, 3600), "h"}, {seconds |> rem(3600) |> div(60), "m"}, {rem(seconds, 60), "s"}]
    |> Enum.reject(&(elem(&1, 0) == 0))
    |> Enum.map_join(" ", fn {n, unit} -> "#{n}#{unit}" end)
  end

  def duration(0), do: "0s"
  def duration(value), do: show(value)

  @doc "A pill for a cell: its variant (`ok`, `warn`, `bad`, `info`, `mut`) and its word."
  def pill(variant, word) do
    assigns = %{variant: variant, word: word}
    ~H|<span class={"pill " <> @variant}><span class="d"></span>{@word}</span>|
  end

  @doc "What to call a record: its `field`, or the start of its id when it has no such field or no value in it."
  def title(record, field)
  def title(%{id: id} = record, field), do: named(field && Map.get(record, field), id)
  def title(_none, _field), do: @none

  defp named(value, _id) when is_binary(value) and value != "", do: value
  defp named(_value, id), do: "#" <> String.slice(to_string(id), 0, 8)

  @doc "The value an input holds, in a form that reads back as the same value: money keeps its currency code."
  def input(%Money{} = value), do: "#{Money.to_currency_code(value)} #{Decimal.to_string(Money.to_decimal(value), :normal)}"
  def input(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  def input(value), do: value
end
