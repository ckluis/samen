defmodule SamenCore.VerifyApiContractTaskTest do
  @moduledoc """
  X9 — `mix samen.verify.api_contract` non-emptiness floor (luminary pre-merge).

  ## The defect this pins

  The task could go silently vacuous: `Snapshot.resource_entry/1` rescues every
  per-resource introspection failure into absence, and a mis-keyed `:ash_domains`
  yields `[]` outright. Before the floor, `--update` wrote an EMPTY snapshot with
  no complaint, and an empty live contract diffed against that empty snapshot
  printed "OK — no structural breaks found." forever — a contract gate that pins
  nothing and can never flip.

  ## The floor

  The task now FAILS CLOSED (exit 1) whenever the LIVE contract discovers zero
  AshJsonApi resources — before writing (`--update`) AND before diffing. Same
  fail-closed shape as `vault_declared_parity` / `oban_queues` /
  `erasure_completeness`.

  ## Why this runs in samen_core

  samen_core's own test-env domains expose ZERO AshJsonApi resources (the
  JSON:API surface lives in the hosts), so a bare run here IS the empty-discovery
  condition — deterministic, no fixture sabotage needed. The POSITIVE control
  (a non-empty live contract passes the floor and diffs green) is demo:
  `demo/test/api_contract_verifier_test.exs` asserts the demo contract is
  non-empty, and demo's ci.sh step 16 runs the full task green against the
  committed 4-resource snapshot.

  ## Exit-code layer

  Subprocess (`System.cmd/3`) because the task exits via `:erlang.halt/1` — the
  same pattern as the vault_declared_parity and pii_reads floor tests.
  """

  use ExUnit.Case, async: false

  @project_dir Path.expand("../", __DIR__)

  describe "RED PATH: fail-closed on empty contract discovery (X9)" do
    @tag :exit_code
    test "mix task exits 1 in --update mode and REFUSES to write an empty snapshot" do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "samen_api_contract_floor_#{System.unique_integer([:positive])}.json"
        )

      on_exit(fn -> File.rm(tmp) end)

      {output, exit_code} =
        System.cmd(
          "mix",
          ["samen.verify.api_contract", "--version", "v1", "--update", "--snapshot", tmp],
          cd: @project_dir,
          env: [{"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert exit_code == 1,
             "Expected exit 1 on empty contract discovery in --update mode (a vacuous " <>
               "snapshot must never be written), got #{exit_code}.\nOutput: #{output}"

      assert output =~ "ZERO AshJsonApi resources",
             "Expected the fail-closed diagnostic, got: #{output}"

      refute File.exists?(tmp),
             "--update WROTE an empty snapshot despite the floor — every future diff " <>
               "would green vacuously (empty vs empty)."
    end

    @tag :exit_code
    test "mix task exits 1 in diff mode (empty-vs-empty must not print OK)" do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "samen_api_contract_empty_#{System.unique_integer([:positive])}.json"
        )

      # A committed-empty snapshot — the exact artifact a pre-floor `--update`
      # run would have produced.
      File.write!(tmp, ~s({\n  "resources": [],\n  "version": "v1"\n}\n))
      on_exit(fn -> File.rm(tmp) end)

      {output, exit_code} =
        System.cmd(
          "mix",
          ["samen.verify.api_contract", "--version", "v1", "--snapshot", tmp],
          cd: @project_dir,
          env: [{"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert exit_code == 1,
             "Expected exit 1 on empty contract discovery in diff mode, got " <>
               "#{exit_code}.\nOutput: #{output}"

      assert output =~ "ZERO AshJsonApi resources",
             "Expected the fail-closed diagnostic, got: #{output}"

      refute output =~ "OK — no structural breaks found",
             "The vacuous green banner printed on an empty-vs-empty diff: #{output}"
    end
  end

  describe "the JSON:API answers of a list's refusals" do
    test "samen_core compiles them with ash_json_api in its build, and AshJsonApi's dispatch finds them" do
      assert Samen.Api.QueryErrors.defined?()
      assert Mix.Tasks.Samen.Verify.ApiContract.error_shapes_problem() == nil

      for module <- Samen.Api.QueryErrors.error_modules() do
        assert AshJsonApi.ToJsonApiError.impl_for(struct(module)) == Module.concat(AshJsonApi.ToJsonApiError, module)
      end
    end

    test "a host where they are missing is told how to get them" do
      problem = Mix.Tasks.Samen.Verify.ApiContract.error_shapes_problem(false)
      assert problem =~ "ash_json_api"
      assert problem =~ "invalid_sort"
      assert problem =~ "mix deps.compile samen_core --force"
    end

    test "every error module has a shape of the fixed 400 form and the shapes name no field" do
      for module <- Samen.Api.QueryErrors.error_modules() do
        assert {code, title, detail, parameter} = Samen.Api.QueryErrors.shape(module)
        assert is_binary(code) and is_binary(title) and is_binary(detail)
        assert parameter in ["sort", "filter", nil]
      end

      assert Samen.Api.QueryErrors.shape(Samen.Api.PageRefused) |> elem(3) == nil
      assert Samen.Api.QueryErrors.shape(String) == nil
    end
  end

  describe "defined?/1 asks the protocol's dispatch" do
    defmodule NoImplProtocol do
      @moduledoc false
      def impl_for(_error), do: nil
      def to_json_api_error(_error), do: %{}
    end

    # dispatches to an implementation of its own that gives exactly the Samen shape: only the dispatch differs
    defmodule OtherImplProtocol do
      @moduledoc false
      def impl_for(error), do: Module.concat(SomeOtherImplementation, error.__struct__)

      def to_json_api_error(error) do
        {code, _title, detail, parameter} = Samen.Api.QueryErrors.shape(error.__struct__)
        %{status_code: 400, code: code, detail: detail, source_parameter: parameter}
      end
    end

    defmodule WrongShapeProtocol do
      @moduledoc false
      def impl_for(error), do: Module.concat(__MODULE__, error.__struct__)

      def to_json_api_error(_error),
        do: %{status_code: 500, code: "invalid_sort", detail: "x", source_parameter: "sort"}
    end

    test "a protocol that dispatches to no implementation, or to a different shape, is not defined" do
      refute Samen.Api.QueryErrors.defined?(NoImplProtocol)
      refute Samen.Api.QueryErrors.defined?(OtherImplProtocol)
      refute Samen.Api.QueryErrors.defined?(WrongShapeProtocol)
      refute Samen.Api.QueryErrors.defined?(ThereIsNoSuchProtocol)
      assert Samen.Api.QueryErrors.defined?(AshJsonApi.ToJsonApiError)
    end

    test "each of the three shapes is checked on its own" do
      impl = fn module -> Module.concat(AshJsonApi.ToJsonApiError, module) end
      assert Enum.all?(Samen.Api.QueryErrors.error_modules(), &Code.ensure_loaded?(impl.(&1)))
      assert Enum.map(Samen.Api.QueryErrors.error_modules(), &Samen.Api.QueryErrors.shape(&1) |> elem(0)) == ["invalid_sort", "invalid_filter", "page_refused"]
    end
  end
end
