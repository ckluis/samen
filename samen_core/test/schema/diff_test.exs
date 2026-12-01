defmodule Samen.Schema.DiffTest do
  @moduledoc "`Samen.Schema.Diff`: what counts as a difference, and that each kind is reported with a positive control (equal shapes report none)."
  use ExUnit.Case, async: true

  alias Samen.Schema.Diff

  defp shape do
    %{
      "columns" => %{"a" => %{"type" => "text", "null" => false, "default" => nil, "precision" => nil, "max_length" => nil}},
      "indexes" => %{"t_a_idx" => "CREATE INDEX t_a_idx ON t USING btree (a)"},
      "constraints" => %{"t_pkey" => %{"type" => "p", "definition" => "PRIMARY KEY (a)"}},
      "triggers" => %{"t_tg" => %{"definition" => "CREATE TRIGGER t_tg ...", "function_md5" => "abc"}},
      "grants" => [["$app_role", "SELECT"]]
    }
  end

  test "equal shapes have no difference, and a table the snapshot does not know is ignored" do
    assert [] == Diff.compare(%{"t" => shape()}, %{"t" => shape(), "other" => shape()})
  end

  test "an absent table, column, index, constraint, trigger and a grant are each reported" do
    assert [%{kind: :table, table: "t", actual: :absent}] = Diff.compare(%{"t" => shape()}, %{})

    changed = fn path, value -> %{"t" => put_in(shape(), path, value)} end

    assert [%{kind: :column, name: "a", expected: %{"type" => "text"}, actual: %{"type" => "bigint"}}] =
             Diff.compare(%{"t" => shape()}, changed.(["columns", "a", "type"], "bigint"))

    assert [%{kind: :index, name: "t_a_idx", actual: :absent}] =
             Diff.compare(%{"t" => shape()}, %{"t" => Map.put(shape(), "indexes", %{})})

    assert [%{kind: :constraint, name: "t_pkey", actual: :absent}] =
             Diff.compare(%{"t" => shape()}, %{"t" => Map.put(shape(), "constraints", %{})})

    assert [%{kind: :trigger, name: "t_tg", actual: :absent}] =
             Diff.compare(%{"t" => shape()}, %{"t" => Map.put(shape(), "triggers", %{})})

    assert [%{kind: :grants, expected: [["$app_role", "SELECT"]]}] =
             Diff.compare(%{"t" => shape()}, changed.(["grants"], [["$app_role", "SELECT"], ["$app_role", "UPDATE"]]))
  end

  test "an extra column the snapshot does not name is a difference too, and format/1 says it in one line" do
    extra = put_in(shape(), ["columns", "b"], %{"type" => "text"})
    [difference] = Diff.compare(%{"t" => shape()}, %{"t" => extra})

    assert difference.name == "b"
    assert difference.expected == :absent
    assert Diff.format(difference) =~ ~s(t column b: expected :absent, found %{"type" => "text"})
    assert Diff.format(%{table: "t", kind: :table, name: nil, expected: :present, actual: :absent}) =~ "table t: expected it present"
  end
end
