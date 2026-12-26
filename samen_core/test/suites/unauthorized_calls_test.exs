defmodule Samen.Suites.UnauthorizedCallsTest do
  @moduledoc """
  Each call of the framework with `authorize?: false` is listed with what it does while its suite is off
  (`samen_core/priv/suites/unauthorized_calls.tsv`, ADR-059 §5). The list is compared with the source, so a new call is not left out.
  """
  use ExUnit.Case, async: true

  alias Samen.Suites.UnauthorizedCalls

  @root Path.expand("../../..", __DIR__)

  test "the list and the source agree, both ways" do
    assert UnauthorizedCalls.problems(@root) == []
    rows = UnauthorizedCalls.listed()
    assert length(rows) > 200
    assert rows == Enum.sort_by(rows, &{&1.file, &1.function}), "the list is sorted by file and function"
  end

  test "a call is found where it is one, and not in a comment, a text or a doc" do
    source = ~S'''
    defmodule X do
      @moduledoc "reads with authorize?: false"
      # Ash.read!(q, authorize?: false)
      @doc "authorize?: false"
      def one(q) when is_map(q), do: Ash.read!(q, authorize?: false)
      defp two(q, on), do: {Ash.read!(q, authorize?: on), "authorize?: false", [authorize?: false] ++ on}
      def three(q), do: if(q, do: Ash.read!(q, authorize?: false), else: Ash.count!(q, scope: nil, authorize?: false))
      def four(q), do: Ash.read!(q, authorize?: true)
    end
    '''

    assert UnauthorizedCalls.functions(source) == ["one/1", "two/2", "three/1", "three/1"]
  end

  test "RED: a call that is missing, one too many, one that is gone and a wrong answer are each said" do
    sources = UnauthorizedCalls.sources(@root)
    rows = UnauthorizedCalls.listed()
    [closed | _] = Enum.filter(rows, &(&1.when_off == "closed" and &1.calls == 1))
    others = rows -- [closed]
    said = fn row -> UnauthorizedCalls.problems(sources, [row | others]) end

    assert [missing] = UnauthorizedCalls.problems(sources, others)
    assert missing =~ "#{closed.file} #{closed.function} has 1 call(s) with `authorize?: false`, the list says nothing"
    assert [two] = said.(%{closed | calls: 2})
    assert two =~ "the list says 2"
    assert Enum.any?(said.(%{closed | function: "nobody/9"}), &(&1 =~ "nobody/9 is listed and has no such call"))
    assert [twice] = UnauthorizedCalls.problems(sources, [closed | rows])
    assert twice =~ "is listed twice"

    for {wrong, words} <- [
          {%{suites: ["biling"]}, "no suite biling can be off"},
          {%{when_off: "perhaps"}, "`perhaps` is none of"},
          {%{by: "Samen.Nothing"}, "there is no module Samen.Nothing"},
          {%{when_off: "asks"}, "does not ask Samen.Suites"},
          {%{when_off: "open", by: ""}, "does not say why"},
          {%{when_off: "wire", by: "Samen.Billing.ManualEntry", part: "S5.3"}, "asks Samen.Suites now"},
          {%{when_off: "wire"}, "does not name the part"},
          {%{when_off: "wire", part: "later"}, "does not name the part"},
          {%{part: "S5.3"}, "so no part is to come"}
        ] do
      assert [problem] = said.(Map.merge(closed, wrong))
      assert problem =~ words
    end
  end

  test "the suites with a call that nothing stops yet are named, and every such call is of Automation" do
    assert Enum.all?(UnauthorizedCalls.listed(), &(&1.when_off != "wire" or &1.file =~ "/automation"))
    assert UnauthorizedCalls.incomplete() == ~w(any automation mailbox outreach)
  end
end
