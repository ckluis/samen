defmodule Samen.AI.ProviderCallbackBypassProbeTest do
  @moduledoc """
  Plan O1 (ADR-043 §3.2 layer 3, the model-call trace) — the PROVIDER-CALLBACK anti-bypass
  probe. `Samen.AI.ChokepointAntiBypassProbeTest` proves how a `%MaskedPayload{}` is
  MINTED; this one proves where a provider callback is INVOKED. Every model call is traced
  at `Samen.AI.Chokepoint.dispatch/4` — so a `complete/2` or `embed/2` invoked anywhere else
  (`seal/3` is public; a module could seal and call an adapter directly) is a call the trace,
  the budget and the EG6 error normalization never see.

  The AST scan (`Samen.AI.ProviderCallScan`) flags, under every app's `lib/`, a `complete` /
  `embed` call whose receiver is a variable named `provider` (or `*_provider`), or a module
  that declares `@behaviour Samen.AI.Provider` (matched by its last name segment, so an alias
  is caught), and `apply/3` of either. The ONE legitimate site is the chokepoint file.

  The honest residual: a provider module held in a variable under another name, or a module
  computed at runtime, is beyond static detection. The anti-tautology fixture below proves the
  scan flags each form it claims to and flags none of the legitimate neighbours.
  """
  use ExUnit.Case, async: true

  import Samen.AI.ProviderCallScan, only: [implementers_in_source: 1, offenders_in_source: 3]

  @repo_root Path.expand("../../..", __DIR__)

  @app_lib_globs ~w(
    samen_core/lib
    samen_web/lib
    samen_anthropic/lib
    samen_stripe/lib
    samen_postmark/lib
    samen_ses/lib
    samen_resend/lib
    demo/lib
    driftwood/lib
    pawchart/lib
    spikes/*/lib
  )

  @allowed_file Path.join(@repo_root, "samen_core/lib/samen/ai/chokepoint.ex")

  defp lib_files do
    @app_lib_globs
    |> Enum.flat_map(&Samen.SourceScan.dirs(@repo_root, &1))
    |> Enum.flat_map(&Samen.SourceScan.files(&1, [".ex"]))
  end

  defp implementer_names(files) do
    files |> Enum.flat_map(&implementers_in_source(Samen.SourceScan.read!(&1))) |> Enum.uniq()
  end

  defp tree_offenders(files, names) do
    for path <- files,
        path != @allowed_file,
        offender <-
          offenders_in_source(Samen.SourceScan.read!(path), Path.relative_to(path, @repo_root), names) do
      offender
    end
  end

  describe "full-tree AST probe: a provider callback is invoked ONLY in Samen.AI.Chokepoint" do
    test "zero provider callbacks invoked outside the chokepoint under any app's lib/" do
      files = lib_files()
      offenders = tree_offenders(files, implementer_names(files))

      assert offenders == [],
             "a model call bypassed Samen.AI.Chokepoint — provider callback(s) invoked OUTSIDE it: " <>
               inspect(offenders)
    end

    test "sanity: the scan walks the real tree and knows the real providers" do
      files = lib_files()
      assert Enum.any?(files, &String.contains?(&1, "/samen_core/lib/"))
      assert Enum.any?(files, &String.contains?(&1, "/samen_anthropic/lib/"))

      names = implementer_names(files)
      for expected <- ["Samen.AI.Provider.Fake", "Samen.AI.Provider.Scripted", "SamenAnthropic.Provider"] do
        assert expected in names, "the implementer scan missed #{expected}: #{inspect(names)}"
      end
    end

    test "the chokepoint file itself IS the (sole) legitimate invocation site" do
      files = lib_files()

      found =
        @allowed_file
        |> Samen.SourceScan.read!()
        |> offenders_in_source("chokepoint.ex", implementer_names(files))
        |> Enum.map(fn {_label, _line, kind} -> kind end)

      assert :provider_var in found, "sanity: the chokepoint must contain the real provider.complete/embed calls"
    end
  end

  describe "the probe catches a bypass (anti-tautology fixture)" do
    @rogue """
    defmodule Samen.AI.RogueProviderBypass do
      alias Samen.AI.Provider.Fake
      alias Samen.AI.Chokepoint

      def via_variable(provider, payload, config), do: provider.complete(payload, config)
      def via_embed_variable(provider, payload, config), do: provider.embed(payload, config)
      def via_pipe(provider, payload, config), do: payload |> provider.complete(config)
      def via_named(llm_provider, payload), do: llm_provider.complete(payload, %{})
      def via_alias(payload), do: Fake.complete(payload, %{})
      def via_full_name(payload), do: Samen.AI.Provider.Scripted.embed(payload, %{})
      def via_apply(provider, payload), do: apply(provider, :complete, [payload, %{}])
      def via_apply_module(payload), do: apply(Samen.AI.Provider.Fake, :embed, [payload, %{}])

      # legitimate neighbours the scan must NOT flag
      def fine_1(scope, ref), do: Samen.AI.complete(scope, ref)
      def fine_2(provider, config, segs), do: Chokepoint.complete(provider, config, :complete, segs)
      def fine_3(provider), do: provider.native_tools?()
      def fine_4(provider), do: provider.simulated?()
      def fine_5(other, payload), do: other.complete(payload, %{})
      def fine_6(payload), do: Enum.map(payload, &String.upcase/1)
    end
    """

    @rogue_implementer """
    defmodule Samen.AI.Provider.RogueAdapter do
      @behaviour Samen.AI.Provider
      def complete(_payload, _config), do: {:error, :not_configured}
      def embed(_payload, _config), do: {:error, :not_configured}
      def self_call(payload), do: RogueAdapter.complete(payload, %{})
    end
    """

    test "RED: a provider callback invoked outside Samen.AI.Chokepoint is detected" do
      names = ["Samen.AI.Provider.Fake", "Samen.AI.Provider.Scripted"]
      found = offenders_in_source(@rogue, "rogue.ex", names)
      lines = found |> Enum.map(fn {_l, line, _k} -> line end) |> Enum.sort()

      # Exactly the eight rogue_* functions, and none of the six `fine_*` neighbours.
      source_lines = String.split(@rogue, "\n")

      flagged_defs =
        Enum.map(lines, fn n -> source_lines |> Enum.at(n - 1) |> String.trim() end)

      assert length(found) == 8, "expected 8 offenders, got #{inspect(found)}"
      assert Enum.all?(flagged_defs, &String.starts_with?(&1, "def via_")), inspect(flagged_defs)

      kinds = found |> Enum.map(fn {_l, _line, k} -> k end) |> Enum.uniq() |> Enum.sort()
      assert kinds == [:apply_provider, :provider_module, :provider_var]
    end

    test "a module declaring the provider behaviour is discovered, and a call to it flags" do
      assert implementers_in_source(@rogue_implementer) == ["Samen.AI.Provider.RogueAdapter"]
      assert implementers_in_source(@rogue) == []

      names = implementers_in_source(@rogue_implementer)
      assert [{_, _, :provider_module}] = offenders_in_source(@rogue_implementer, "x.ex", names)
    end

    test "DIRECT DETECTOR TABLE: forms flag; unrelated calls do not" do
      names = ["Samen.AI.Provider.Fake"]
      assert [{_, _, :provider_var}] = offenders_in_source("provider.complete(p, c)", "t", names)
      assert [{_, _, :provider_var}] = offenders_in_source("provider.embed(p, c)", "t", names)
      assert [{_, _, :provider_module}] = offenders_in_source("Fake.complete(p, c)", "t", names)
      assert [{_, _, :provider_module}] = offenders_in_source("Samen.AI.Provider.Fake.embed(p, c)", "t", names)
      assert [{_, _, :apply_provider}] = offenders_in_source("apply(provider, :embed, [p, c])", "t", names)

      assert offenders_in_source("Samen.AI.complete(scope, ref)", "t", names) == []
      assert offenders_in_source("Samen.AI.Chokepoint.complete(provider, c, :complete, s)", "t", names) == []
      assert offenders_in_source("provider.native_tools?()", "t", names) == []
      assert offenders_in_source("other.complete(p, c)", "t", names) == []
      assert offenders_in_source("Foo.Bar.complete(p, c)", "t", names) == []
      # A line that is not Elixir falls back to nothing (it is not a lib .ex source).
      assert offenders_in_source("not elixir ((", "t", names) == []
    end
  end
end
