defmodule Samen.AI.ProviderCallbackBypassProbeTest do
  @moduledoc """
  Plan O1 (ADR-043 §3.2 layer 3, the model-call trace) — the PROVIDER-CALLBACK anti-bypass
  probe. `Samen.AI.ChokepointAntiBypassProbeTest` proves how a `%MaskedPayload{}` is
  MINTED; this one proves where a provider callback is INVOKED. Every model call is traced
  at `Samen.AI.Chokepoint.dispatch/4` — so a `complete/2` or `embed/2` invoked anywhere else
  (`seal/3` is public; a module could seal and call an adapter directly) is a call the trace,
  the budget and the EG6 error normalization never see.

  The AST scan (`Samen.AI.ProviderCallScan`) flags, under every app's `lib/`, ANY remote call named
  `complete/2` or `embed/2` (the arities `Samen.AI.Provider` declares for its two dispatch callbacks) whose
  receiver is not a literal module that fails to implement the behaviour: a variable of any name (`provider`,
  `embedder`, `adapter`, `mod`, `impl`), a module attribute or an expression (`@provider`, `config.provider`), a
  literal module that declares `@behaviour Samen.AI.Provider` (also through an `alias ... as:`), a capture
  (`&provider.complete/2`), and `apply/3`, `Kernel.apply/3` and `:erlang.apply/3` with those function names or with
  a non-literal function name on a provider-like receiver. A pipe is expanded first. The ONE legitimate site is the
  chokepoint file; a `complete`/`embed` that is not a provider's is allowed only by `@allowlist` below, each
  entry justified. `simulated?/0` and `native_tools?/0` dispatch no model call and are not scanned.

  The anti-tautology fixture below proves the scan flags each form it claims to and flags none
  of the legitimate neighbours.
  """
  use ExUnit.Case, async: true

  import Samen.AI.ProviderCallScan,
    only: [implementers_in_source: 1, offenders_in_source: 3, offenders_with_receivers: 3]

  @repo_root Path.expand("../../..", __DIR__)

  @app_lib_globs ~w(
    samen_core/lib
    samen_web/lib
    samen_anthropic/lib
    samen_stripe/lib
    samen_postmark/lib
    samen_ses/lib
    samen_kms_aws/lib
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

  # The explicit allowlist of a `complete`/`embed` call the scan hits that is NOT a provider callback:
  # `{repo-relative file, receiver source text, why}`. Empty today: nothing in the tree other than the
  # chokepoint calls a non-literal-receiver `complete/2` or `embed/2`. An entry needs a reason a reviewer can check.
  @allowlist []

  defp allowed?({label, _line, _kind, receiver}) do
    Enum.any?(@allowlist, fn {file, recv, _why} -> file == label and recv == receiver end)
  end

  defp tree_offenders(files, names) do
    for path <- files,
        path != @allowed_file,
        {label, line, kind, receiver} = offender <-
          offenders_with_receivers(Samen.SourceScan.read!(path), Path.relative_to(path, @repo_root), names),
        not allowed?(offender) do
      {label, line, kind, receiver}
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
      alias Samen.AI.Provider.Scripted, as: Aliased
      alias Samen.AI.Chokepoint

      @provider Samen.AI.Provider.Fake

      def via_variable(provider, payload, config), do: provider.complete(payload, config)
      def via_embed_variable(provider, payload, config), do: provider.embed(payload, config)
      def via_pipe(provider, payload, config), do: payload |> provider.complete(config)
      def via_named(llm_provider, payload), do: llm_provider.complete(payload, %{})
      def via_alias(payload), do: Fake.complete(payload, %{})
      def via_full_name(payload), do: Samen.AI.Provider.Scripted.embed(payload, %{})
      def via_apply(provider, payload), do: apply(provider, :complete, [payload, %{}])
      def via_apply_module(payload), do: apply(Samen.AI.Provider.Fake, :embed, [payload, %{}])

      # the forms an independent review found the first scan missed
      def via_embedder(embedder, payload, config), do: embedder.embed(payload, config)
      def via_adapter(adapter, payload, config), do: adapter.complete(payload, config)
      def via_mod(mod, payload, config), do: mod.embed(payload, config)
      def via_impl(impl, payload, config), do: impl.complete(payload, config)
      def via_other_name(other, payload), do: other.complete(payload, %{})
      def via_kernel_apply(provider, payload), do: Kernel.apply(provider, :complete, [payload, %{}])
      def via_erlang_apply(provider, payload), do: :erlang.apply(provider, :embed, [payload, %{}])
      def via_apply_dynamic_fun(provider, fun, payload), do: apply(provider, fun, [payload, %{}])
      def via_apply_dynamic_fun_attr(fun, payload), do: apply(@provider, fun, [payload, %{}])
      def via_apply_embedder_dynamic(embedder, fun, payload), do: Kernel.apply(embedder, fun, [payload, %{}])
      def via_attribute(payload), do: @provider.complete(payload, %{})
      def via_expression(config, payload), do: config.provider.complete(payload, %{})
      def via_call_result(list, payload), do: hd(list).embed(payload, %{})
      def via_aliased_as(payload), do: Aliased.complete(payload, %{})
      def via_capture(provider), do: &provider.complete/2
      def via_pipe_embedder(embedder, payload), do: payload |> embedder.embed(%{})

      # legitimate neighbours the scan must NOT flag
      def fine_1(scope, ref), do: Samen.AI.complete(scope, ref)
      def fine_2(provider, config, segs), do: Chokepoint.complete(provider, config, :complete, segs)
      def fine_3(provider), do: provider.native_tools?()
      def fine_4(provider), do: provider.simulated?()
      def fine_5(payload), do: Enum.map(payload, &String.upcase/1)
      def fine_6(scope, source), do: Samen.AI.embed(scope, source)
      def fine_7(p, c), do: __MODULE__.complete(p, c)
      def fine_8(mod, fun, args), do: apply(mod, fun, args)
      def fine_9(provider, payload), do: provider.complete(payload)
      def fine_10(payload), do: apply(Enum, :map, [payload, & &1])
      def fine_11(payload), do: Foo.Bar.complete(payload, %{})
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

    test "RED: a provider callback invoked outside Samen.AI.Chokepoint is detected, in every form" do
      names = ["Samen.AI.Provider.Fake", "Samen.AI.Provider.Scripted"]
      found = offenders_in_source(@rogue, "rogue.ex", names)
      lines = found |> Enum.map(fn {_l, line, _k} -> line end) |> Enum.sort()
      source_lines = String.split(@rogue, "\n")
      flagged_defs = Enum.map(lines, fn n -> source_lines |> Enum.at(n - 1) |> String.trim() end)

      rogue_count = source_lines |> Enum.count(&String.contains?(&1, "def via_"))
      assert rogue_count == 24
      assert length(found) == rogue_count, "expected #{rogue_count} offenders, got #{inspect(found)}"
      assert Enum.all?(flagged_defs, &String.starts_with?(&1, "def via_")), inspect(flagged_defs)
      assert Enum.uniq(flagged_defs) == flagged_defs, "every rogue function is flagged exactly once"

      kinds = found |> Enum.map(fn {_l, _line, k} -> k end) |> Enum.uniq() |> Enum.sort()
      assert kinds == [:apply_provider, :capture, :non_literal_receiver, :provider_module, :provider_var]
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
      assert [{_, _, :provider_var}] = offenders_in_source("other.complete(p, c)", "t", names)
      assert [{_, _, :provider_var}] = offenders_in_source("embedder.embed(p, c)", "t", names)
      assert [{_, _, :provider_var}] = offenders_in_source("p |> adapter.embed(c)", "t", names)
      assert [{_, _, :non_literal_receiver}] = offenders_in_source("@provider.complete(p, c)", "t", names)
      assert [{_, _, :non_literal_receiver}] = offenders_in_source("config.provider.embed(p, c)", "t", names)
      assert [{_, _, :apply_provider}] = offenders_in_source("Kernel.apply(provider, :complete, [p, c])", "t", names)
      assert [{_, _, :apply_provider}] = offenders_in_source(":erlang.apply(provider, :embed, [p, c])", "t", names)
      assert [{_, _, :apply_provider}] = offenders_in_source("apply(embedder, fun, [p, c])", "t", names)
      assert [{_, _, :capture}] = offenders_in_source("&embedder.embed/2", "t", names)
      assert [{_, _, :provider_module}] = offenders_in_source("alias Samen.AI.Provider.Fake, as: F\nF.embed(p, c)", "t", names)
      assert [{_, _, :provider_module}] = offenders_in_source("alias Samen.AI.Provider.{Fake}\nFake.embed(p, c)", "t", names)
      assert offenders_in_source("Foo.Bar.complete(p, c)", "t", names) == []
      assert offenders_in_source("__MODULE__.complete(p, c)", "t", names) == []
      assert offenders_in_source("provider.complete(p)", "t", names) == []
      assert offenders_in_source("apply(mod, fun, args)", "t", names) == []
      assert offenders_in_source("apply(Enum, :map, [l, f])", "t", names) == []
      # A line that is not Elixir falls back to nothing (it is not a lib .ex source).
      assert offenders_in_source("not elixir ((", "t", names) == []
    end
  end
end
