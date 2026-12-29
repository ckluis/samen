defmodule Samen.UI.ValueTest do
  @moduledoc "How a value reads on a generated screen and in its form, and that neither opens a vault value."
  use ExUnit.Case, async: true
  use Samen.MaskingCase

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.UI.Value

  @masked %Samen.Masked{token: "vt_0123456789abcdef0123456789abcdef", label: :mail}

  test "each kind of value reads as a person writes it, and a missing one is a dash" do
    for {value, text} <- [
          {nil, "—"},
          {"", "—"},
          {"plain", "plain"},
          {true, "Yes"},
          {false, "No"},
          {:in_review, "In review"},
          {12, "12"},
          {Decimal.new("1E+3"), "1000"},
          {~D[2031-04-17], "2031-04-17"},
          {~U[2031-04-17 09:30:00Z], "2031-04-17 09:30 UTC"},
          {Money.new(:USD, "12.34"), "$12.34"},
          {%{a: 1}, "—"}
        ],
        do: assert(Value.show(value) == text)

    assert Value.percent(Decimal.new("42.50")) == "42.50%"
    assert Value.percent(nil) == "—"
    assert for(s <- [5400, 59, 3600, 0, nil], do: Value.duration(s)) == ["1h 30m", "59s", "1h", "0s", "—"]
  end

  test "a pill has its variant and its word, and the word is escaped" do
    html = "ok" |> Value.pill("<b>In use</b>") |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
    assert html == ~s(<span class="pill ok"><span class="d"></span>&lt;b&gt;In use&lt;/b&gt;</span>)
  end

  test "an entry is called by its field, or by the start of its id" do
    id = "0a1b2c3d-0000-4000-8000-000000000000"
    assert Value.title(%{id: id, name: "Acme"}, :name) == "Acme"
    assert Value.title(%{id: id, name: nil}, :name) == "#0a1b2c3d"
    assert Value.title(%{id: id}, nil) == "#0a1b2c3d"
    assert Value.title(nil, :name) == "—"
    assert Value.title(%Ash.NotLoaded{}, :name) == "—"
  end

  test "what an input holds reads back as the same value" do
    for {type, value} <- [
          {Samen.Type.Money, Money.new(:USD, "12.34")},
          {Samen.Type.Money, Money.new(:JPY, 1200)},
          {Samen.Type.Money, Money.new(:EUR, "0.05")},
          {:decimal, Decimal.new("1E+3")}
        ] do
      {:ok, read} = Ash.Type.cast_input(Ash.Type.get_type(type), Value.input(value), [])
      assert Value.input(read) == Value.input(value)
      if type == :decimal, do: assert(Decimal.equal?(read, value)), else: assert(Money.equal?(read, value))
    end

    form = Phoenix.Component.to_form(%{"price" => Money.new(:USD, "12.34")}, as: "item")
    assert render_component(&Samen.UI.form_field/1, %{field: form[:price], label: "Price"}) =~ ~s(value="USD 12.34")
  end

  test "masked: every function hands a masked value on, and it renders as the mask" do
    for f <- [&Value.show/1, &Value.percent/1, &Value.duration/1, &Value.input/1] do
      assert f.(@masked) == @masked
      assert_masked_dom!(@masked |> f.() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary(), ["ada@example.test"])
    end

    # The clear value of the tenant plane does show, and the same scan finds it.
    assert_plane_clear!(Value.show("ada@example.test"), "ada@example.test")
    assert_leak_detected!(Value.show("ada@example.test"), "ada@example.test")
  end

  test "masked: a masked name does not become the title of an entry" do
    assert Value.title(%{id: "0a1b2c3d-0000", name: @masked}, :name) == "#0a1b2c3d"
  end
end
