defmodule Samen.SurfaceTest do
  @moduledoc """
  The public surface (ADR-062): what the list holds, and what a frozen list refuses. The committed list of each package is compared in
  that package's own suite; this module does it for samen_core and proves the comparison on lists of its own.
  """
  use ExUnit.Case, async: true

  alias Samen.Surface

  @root Path.expand("..", __DIR__)

  setup_all do
    %{now: Surface.entries(:samen_core, @root)}
  end

  describe "what the list holds" do
    test "a documented function with every arity a default gives, and none that is hidden or has no documentation", %{now: now} do
      assert "module Samen.Files" in now
      assert "function Samen.AbbrevRegistry.validate_host/4" in now
      assert "function Samen.AbbrevRegistry.validate_host/5" in now
      refute "function Samen.AbbrevRegistry.validate_host/3" in now

      # a module with `@moduledoc false` is not there at all, whatever its functions say
      refute Enum.any?(now, &(&1 =~ "Samen.Surface"))
      # nor is a function without `@doc` in a documented module
      assert "module Samen.SingleNode.Lease" in now
      assert function_exported?(Samen.SingleNode.Lease, :init, 1)
      refute "function Samen.SingleNode.Lease.init/1" in now
      refute Enum.any?(now, &(&1 =~ "SamenCore."))
    end

    test "callbacks, and which of them an implementation must have", %{now: now} do
      assert "callback! Samen.Automation.Action.run/2" in now
      assert "callback Samen.Automation.Action.undo/3" in now
      refute "callback! Samen.Automation.Action.undo/3" in now
    end

    test "Mix tasks with their documented options", %{now: now} do
      assert "task samen.gen.app" in now
      assert "flag samen.gen.app --prefix" in now
      assert "flag samen.abbrev.reserve --carried-over" in now
      # also where the options are in the call that reads them, and not of a task that only names the command
      assert "flag samen.abbrev.extract --leave-out" in now
      assert "flag samen.verify.openapi --update" in now
      refute "flag samen.gen.app --update" in now
      # an option of another program that a task's documentation mentions is no option of ours
      refute Enum.any?(now, &(&1 =~ ~r/^flag \S+ --warnings-as-errors$/))
      refute "task samen.surface" in now
    end

    test "config keys, read directly, through a pipe, an alias, an attribute or the module itself, without the seams of tests", %{now: now} do
      for key <- [":host_domains", ":secret_vaults", "Samen.Approvals", "Samen.SingleNode", "Samen.Delivery.Chokepoint"], do: assert("config samen_core #{key}" in now, key)
      assert "config <app> :operator_org_id" in now
      refute "config samen_core :impersonation_audit_fault" in now
    end

    test "the resource DSL, the framework's tables with their columns, its suites and its abbrevs", %{now: now} do
      assert "dsl Samen.Extension samen abbrev:" in now
      assert "dsl Samen.Pii pii pii_attribute vault:" in now
      assert "column aud_chain.ach_org_id" in now
      assert "table tam_table" in now
      assert "suite Samen.Scopes.Identity" in now
      assert "column ido_org.ido_id" in now
      assert "abbrev aud Samen.AuditEvent" in now
    end
  end

  describe "the comparison" do
    @listed MapSet.new(["module A", "function A.f/1", "callback! A.g/1", "module B"])

    defp file(frozen \\ "1.0.0"), do: %{frozen: frozen, entries: @listed}

    test "a frozen list refuses an entry that is gone, until the next major version" do
      now = MapSet.delete(@listed, "function A.f/1")
      assert {:error, reason} = Surface.check(file(), now, "1.4.0")
      assert reason =~ "breaks what 1.0.0 promised"
      assert reason =~ "! function A.f/1"
      assert {:error, _} = Surface.update(file(), now, "1.4.0")
      assert {:error, _} = Surface.freeze(file(), now, "1.4.0")

      assert {:ok, %{frozen: "1.0.0", entries: ^now}} = Surface.update(file(), now, "2.0.0")
      assert {:ok, %{frozen: "2.0.0", entries: ^now}} = Surface.freeze(file(), now, "2.0.0")
    end

    test "a frozen list takes a new entry, and has to hold it" do
      now = MapSet.put(@listed, "function A.h/0")
      assert {:error, reason} = Surface.check(file(), now, "1.1.0")
      assert reason =~ "--write"
      assert reason =~ "+ function A.h/0"
      assert {:ok, updated} = Surface.update(file(), now, "1.1.0")
      assert {:ok, %{gone: [], new: []}} = Surface.check(updated, now, "1.1.0")
      assert {:error, _} = Surface.check(updated, @listed, "1.1.0")
    end

    test "a new callback an implementation must have breaks a listed behaviour; an optional one, or one of a new behaviour, does not" do
      assert {:error, reason} = Surface.update(file(), MapSet.put(@listed, "callback! A.new/2"), "1.1.0")
      assert reason =~ "! callback! A.new/2"
      assert {:ok, _} = Surface.update(file(), MapSet.put(@listed, "callback A.new/2"), "1.1.0")
      assert {:ok, _} = Surface.update(file(), MapSet.union(@listed, MapSet.new(["module C", "callback! C.new/2"])), "1.1.0")

      optional = @listed |> MapSet.delete("callback! A.g/1") |> MapSet.put("callback A.g/1")
      assert {:ok, now_optional} = Surface.update(file(), optional, "1.1.0")
      assert {:error, _} = Surface.update(now_optional, @listed, "1.1.0")
    end

    test "an open list refuses nothing and says what differs" do
      now = @listed |> MapSet.delete("module B") |> MapSet.put("module C")
      assert {:ok, %{gone: ["module B"], new: ["module C"], breaking: []}} = Surface.check(file(nil), now, "0.1.0")
      assert {:ok, %{frozen: nil, entries: ^now}} = Surface.update(file(nil), now, "0.1.0")
    end

    test "only a release of 1.0.0 or higher freezes a list" do
      for version <- ["0.9.0", "1.0.0-rc.1"], do: assert({:error, _} = Surface.freeze(file(nil), @listed, version))
      assert {:ok, %{frozen: "1.0.0"}} = Surface.freeze(file(nil), @listed, "1.0.0")
    end

    @tag :tmp_dir
    test "a list reads back as it was written", %{tmp_dir: dir} do
      File.mkdir_p!(Path.dirname(Surface.path(dir)))

      for frozen <- [nil, "1.0.0"] do
        File.write!(Surface.path(dir), Surface.encode(file(frozen)))
        assert Surface.read!(dir) == file(frozen)
      end

      File.write!(Surface.path(dir), "module A\n")
      assert_raise CaseClauseError, fn -> Surface.read!(dir) end
    end
  end

  test "the committed list of samen_core allows the code of now", %{now: now} do
    assert {:ok, _} = Surface.check(Surface.read!(@root), now, Mix.Project.config()[:version])
  end

  test "docs/compatibility.md explains each kind of entry", %{now: now} do
    page = File.read!(Path.expand("../docs/compatibility.md", @root))
    kinds = now |> Enum.map(&hd(String.split(&1, " "))) |> Enum.uniq()
    assert length(kinds) == 13
    for kind <- kinds, do: assert(page =~ "`#{kind}`", "the page does not say what `#{kind}` means")
  end
end
