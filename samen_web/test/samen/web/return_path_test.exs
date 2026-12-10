defmodule Samen.Web.ReturnPathTest do
  @moduledoc """
  `Samen.Web.ReturnPath.safe/2`, the one rule for a `return_to`: a same-site path is kept, every other input answers the
  caller's default. Each refusal is paired with the kept path that proves the rule is not "always the default".
  """
  use ExUnit.Case, async: true

  alias Samen.Web.ReturnPath

  @default "/landing"

  test "a same-site path is kept, with its query" do
    assert ReturnPath.safe("/billing", @default) == "/billing"
    assert ReturnPath.safe("/billing/invoices?page=2", @default) == "/billing/invoices?page=2"
  end

  test "the root alone, an empty value and a non-text value answer the default" do
    assert ReturnPath.safe("/", @default) == @default
    assert ReturnPath.safe("", @default) == @default
    assert ReturnPath.safe(nil, @default) == @default
    assert ReturnPath.safe(%{"a" => "b"}, @default) == @default
  end

  test "a path starting // answers the default" do
    assert ReturnPath.safe("//evil.example", @default) == @default
    assert ReturnPath.safe("//", @default) == @default
  end

  test "a backslash directly after the slash answers the default" do
    assert ReturnPath.safe("/\\evil.example", @default) == @default
  end

  test "a tab directly after the slash answers the default" do
    assert ReturnPath.safe("/\t/evil.example", @default) == @default
  end

  test "an absolute URL and a bare host answer the default" do
    assert ReturnPath.safe("https://evil.example", @default) == @default
    assert ReturnPath.safe("evil.example", @default) == @default
  end
end
