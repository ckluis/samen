defmodule Samen.AI.ModelCallTraceAgent do
  @moduledoc false
  use Samen.AI.Agent,
    name: "trace.agent",
    goal_prompt: "Answer directly. Reply FINAL: <answer> when done.",
    tools: []
end

defmodule Samen.AI.ModelCallTraceTest do
  @moduledoc """
  Plan O1 step 1 (ADR-043 §3.2b amendment, ADR-052 amendment) — the model-call TRACE: one
  `[:samen, :ai, :model_call]` telemetry span and one `samen.ai.model_call` OpenTelemetry span
  per call dispatched through `Samen.AI.Chokepoint`.

  The trace holds an org id, code-constant keys, a pattern-checked model id, integers and
  closed-set values — NEVER prompt or completion text, an actor or user id, or a vault token.
  The canary test is the proof; its CONTROL shows the canary really was in the sealed payload
  the provider received, so the absence in the trace is a property, not an empty scan.

  Emission can never change a call's result: trace code is guarded, the provider call is not.
  """
  use ExUnit.Case, async: false

  import Samen.VaultTokenAssert

  require Record

  Record.defrecord(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  alias Samen.AI.{Chokepoint, Completion, MaskedPayload, Provider, Trace}
  alias Samen.AI.ModelCallTraceProvider, as: Raw
  alias Samen.Masked

  @res SamenCore.Support.RevealDomain.RevealPerson
  @canary "canary-trace-3k4j5h@leak.example"
  @vt_token "vt_" <> String.duplicate("b", 32)
  @org "5b0f2c4e-6a1d-4f3e-9c7a-2d8e1f0a3b4c"

  @events [
    [:samen, :ai, :model_call, :start],
    [:samen, :ai, :model_call, :stop],
    [:samen, :ai, :model_call, :exception]
  ]

  setup do
    Samen.TestSandbox.shared!(SamenCore.TestRepo)
    Provider.Fake.reset()

    # Only events emitted by THIS process: handlers are global and the suite is parallel.
    test_pid = self()
    id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach_many(
      id,
      @events,
      fn event, measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:trace, event, measurements, metadata})
      end,
      nil
    )

    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())

    on_exit(fn ->
      :telemetry.detach(id)
      :otel_simple_processor.set_exporter(:otel_exporter_pid, :undefined)
    end)

    field = @res |> Samen.Pii.Info.pii_attributes() |> Enum.at(0) |> Map.get(:name)
    rid = "11111111-1111-1111-1111-111111111111"

    rec =
      @res
      |> struct(id: rid, display_name: "Canary Corp")
      |> Map.put(field, Masked.new(@vt_token, field))

    grant_on = [
      grant_egress?: true,
      grant: Samen.AI.ModelCallTraceAllowGrant,
      vault: Samen.AI.ModelCallTraceVault,
      repo: :fake_repo
    ]

    %{rec: rec, grant_on: grant_on}
  end

  defp events(kind), do: collect_events(kind, [])

  defp collect_events(kind, acc) do
    receive do
      {:trace, [:samen, :ai, :model_call, ^kind], _, _} = m -> collect_events(kind, [m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp spans do
    collect_spans([]) |> Enum.filter(&(span(&1, :name) == "samen.ai.model_call"))
  end

  defp collect_spans(acc) do
    receive do
      {:span, s} -> collect_spans([s | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  defp attrs(s), do: s |> span(:attributes) |> :otel_attributes.map()

  defp usage(i, c, o), do: %{input_tokens: i, cached_input_tokens: c, output_tokens: o}

  defp scope(org), do: %Samen.Scope{actor: %{id: "u:#{org}", org_id: org, role: :member, plane: :tenant}}

  # ---------------------------------------------------------------------------------------
  describe "the canary" do
    test "RED: with grant egress ON a plaintext canary in the payload is absent from the trace; CONTROL: the Fake provider got it",
         %{rec: rec, grant_on: grant_on} do
      assert {:ok, %Completion{}} =
               Chokepoint.complete(
                 Provider.Fake,
                 %{},
                 :complete,
                 ["prompt-text-zq81"],
                 [
                   actor: %{plane: :operator},
                   bindings: [{[rec], @res}],
                   trace: %{org_id: @org, agent: "support.reply"}
                 ] ++ grant_on
               )

      # CONTROL: the plaintext canary IS in the payload the provider received (grant path).
      [{:complete, sent}] = Provider.Fake.sent_payloads()
      assert Enum.any?(sent.segments, &(to_string(&1) =~ @canary)), "the control is vacuous: no canary was sent"

      # Non-vacuous: the trace really was emitted, with its identifying fields.
      assert [{:trace, _, start_m, start_meta}] = events(:start)
      assert [{:trace, _, stop_m, stop_meta}] = events(:stop)
      assert start_meta.org_id == @org and start_meta.agent == "support.reply"
      assert stop_meta.call_id == start_meta.call_id
      assert is_integer(stop_m.duration)

      [s] = spans()
      assert attrs(s)["samen.ai.call_id"] == start_meta.call_id

      dump = inspect({start_m, start_meta, stop_m, stop_meta, attrs(s), span(s, :events)}, limit: :infinity)
      refute dump =~ @canary, "the plaintext canary reached the trace"
      refute_vault_token(dump, "a vt_ token reached the trace")
      refute dump =~ "prompt-text-zq81", "prompt text reached the trace"
    end

    test "RED: the trace never carries an actor or user id" do
      actor = %{id: "actor-id-7f3a9c", org_id: @org, role: :member, plane: :tenant}

      assert {:ok, _} =
               Chokepoint.complete(Provider.Fake, %{}, :complete, ["hi"],
                 actor: actor,
                 trace: %{org_id: @org, agent: nil}
               )

      dump =
        inspect({events(:start), events(:stop), Enum.map(spans(), &attrs/1)}, limit: :infinity)

      refute dump =~ "actor-id-7f3a9c"
      # CONTROL: the org id IS in the trace, so the scan can see ids.
      assert dump =~ @org
    end
  end

  # ---------------------------------------------------------------------------------------
  describe "outcomes" do
    test "RED: a provider error still emits one stop event with outcome error and its token usage" do
      assert {:error, :context_overflow} =
               Chokepoint.complete(Raw, %{return: {:error, :context_overflow, usage(11, 3, 5)}}, :complete, ["p"],
                 trace: %{org_id: @org}
               )

      assert [{:trace, _, m, meta}] = events(:stop)
      assert meta.outcome == :error
      assert meta.error_kind == :context_overflow
      assert {m.input_tokens, m.cached_input_tokens, m.output_tokens} == {11, 3, 5}

      [s] = spans()
      assert attrs(s)["samen.ai.outcome"] == "error"
      assert attrs(s)["gen_ai.usage.input_tokens"] == 11
      assert attrs(s)["gen_ai.usage.output_tokens"] == 5

      # CONTROL: a success carries outcome ok and no error kind.
      assert {:ok, _} =
               Chokepoint.complete(
                 Raw,
                 %{return: {:ok, %Completion{text: "t", model: "m-1", usage: usage(7, 0, 2)}}},
                 :complete,
                 ["p"],
                 trace: %{org_id: @org}
               )

      assert [{:trace, _, m2, meta2}] = events(:stop)
      assert meta2.outcome == :ok and meta2.error_kind == nil
      assert {m2.input_tokens, m2.output_tokens} == {7, 2}
    end

    test "how much of the input was written to the cache is on the event and the span when the provider says it, and on neither when it does not" do
      for {written, seen} <- [{4, 4}, {0, 0}, {11, 11}, {12, nil}, {-1, nil}, {"4", nil}, {nil, nil}] do
        usage = Map.put(usage(11, 3, 5), :cache_write_input_tokens, written)
        assert {:ok, _} = Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t", model: "m-1", usage: usage}}}, :complete, ["p"], trace: %{org_id: @org})
        assert [{:trace, _, m, _meta}] = events(:stop)
        [s] = spans()
        assert {written, m[:cache_write_input_tokens], attrs(s)["samen.ai.cache_write_input_tokens"]} == {written, seen, seen}
        assert Map.has_key?(m, :cache_write_input_tokens) == (seen != nil)
        assert m.input_tokens == 11
      end
    end

    test "RED: an unbounded provider error carries only a closed error kind" do
      assert {:error, {:provider_error, Raw}} =
               Chokepoint.complete(Raw, %{return: {:error, %{echo: @canary}}}, :complete, ["p"], trace: %{org_id: @org})

      assert [{:trace, _, _, meta}] = events(:stop)
      assert meta.error_kind == :provider_error
      refute inspect(meta) =~ @canary
    end

    test "RED: a refused seal emits no model-call event; CONTROL: an accepted call emits" do
      assert {:error, :pii_egress_refused} =
               Chokepoint.complete(Provider.Fake, %{}, :complete, [@vt_token], trace: %{org_id: @org})

      assert events(:start) == [] and events(:stop) == []
      assert spans() == []

      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["fine"], trace: %{org_id: @org})
      assert [_] = events(:stop)
    end

    test "RED: every dispatched completion and embed emits exactly one start and one stop" do
      for n <- 1..3 do
        assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["c#{n}"], trace: %{org_id: @org})
      end

      for n <- 1..2 do
        assert {:ok, _} = Chokepoint.embed(Provider.Fake, %{}, ["e#{n}"], trace: %{org_id: @org})
      end

      stops = events(:stop)
      assert length(stops) == 5
      assert stops |> Enum.map(fn {:trace, _, _, m} -> m.call_id end) |> Enum.uniq() |> length() == 5
      kinds = Enum.map(stops, fn {:trace, _, _, m} -> m.kind end)
      assert Enum.count(kinds, &(&1 == :complete)) == 3
      assert Enum.count(kinds, &(&1 == :embed)) == 2
      assert length(spans()) == 5
    end

    test "the stop event reports simulated and the dispatched provider" do
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], trace: %{org_id: @org})
      assert [{:trace, _, _, meta}] = events(:stop)
      assert meta.simulated == true
      assert meta.provider == "Samen.AI.Provider.Fake"
    end
  end

  # ---------------------------------------------------------------------------------------
  describe "the model id" do
    test "RED: a model id outside the identifier pattern is stored as nil" do
      for bad <- ["not a model", "claude haiku " <> @canary, String.duplicate("a", 101), "", nil, 42] do
        assert {:ok, _} =
                 Chokepoint.complete(
                   Raw,
                   %{return: {:ok, %Completion{text: "t", model: bad}}, model: bad},
                   :complete,
                   ["p"],
                   trace: %{org_id: @org},
                   meta: %{model: "also bad!"}
                 )

        assert [{:trace, _, _, meta}] = events(:stop)
        assert meta.model == nil, "model #{inspect(bad)} was recorded"
        assert Enum.all?(spans(), &(not Map.has_key?(attrs(&1), "gen_ai.response.model")))
      end

      assert {:ok, _} =
               Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t", model: "claude-haiku-5-5"}}}, :complete, ["p"],
                 trace: %{org_id: @org}
               )

      assert [{:trace, _, _, %{model: "claude-haiku-5-5"}}] = events(:stop)
    end

    test "RED: a provider-qualified or version-pinned model id is accepted; an email, a path escape and an over-long id are refused" do
      accepted = [
        "claude-haiku-5-5",
        "anthropic/claude-haiku-5-5",
        "publishers/anthropic/models/claude-3-5-sonnet-v2@20241022",
        "claude-opus-4@latest",
        "anthropic.claude-3-sonnet-20240229-v1:0",
        String.duplicate("a", 100)
      ]

      refused = [
        "name@example.com",
        "canary-trace-3k4j5h@leak.example",
        "claude@2024",
        "claude@20241022@20241022",
        "@20241022",
        "a/../b",
        "/absolute",
        "a//b",
        "a/",
        "a/b/c/d/e",
        "a b",
        "a\nb",
        "claude-haiku-5-5\n",
        String.duplicate("a", 101),
        String.duplicate("a/", 60) <> "a",
        "",
        nil,
        42
      ]

      for ok <- accepted, do: assert(Trace.model_identifier?(ok), "#{inspect(ok)} was refused")
      for bad <- refused, do: refute(Trace.model_identifier?(bad), "#{inspect(bad)} was accepted")
      assert Trace.model_identifier("anthropic/claude-haiku-5-5") == "anthropic/claude-haiku-5-5"
      assert Trace.model_identifier("name@example.com") == nil

      # End to end: the stop event carries the qualified id, and nothing for an email.
      for {model, expected} <- [{"anthropic/claude-haiku-5-5", "anthropic/claude-haiku-5-5"}, {"name@example.com", nil}] do
        assert {:ok, _} =
                 Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t", model: model}}}, :complete, ["p"], trace: %{org_id: @org})

        assert [{:trace, _, _, %{model: ^expected}}] = events(:stop)
      end

      # The agent and provider labels keep the narrower pattern: no `@` or `/` there.
      refute Trace.identifier?("anthropic/claude-haiku-5-5")
      refute Trace.identifier?("a@20241022")
    end

    test "the requested model falls back to the sealed meta, then to the config" do
      assert {:ok, _} =
               Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t"}}, model: "cfg-model"}, :complete, ["p"],
                 trace: %{org_id: @org}
               )

      assert [{:trace, _, _, %{model: "cfg-model"}}] = events(:stop)

      assert {:ok, _} =
               Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t"}}, model: "cfg-model"}, :complete, ["p"],
                 trace: %{org_id: @org},
                 meta: %{model: "meta-model"}
               )

      assert [{:trace, _, _, %{model: "meta-model"}}] = events(:stop)
    end
  end

  # ---------------------------------------------------------------------------------------
  describe "the span attribute allowlist" do
    test "RED: a disallowed model-call span attribute is stripped from the exported span" do
      Samen.Tracer.with_model_call_span(
        "samen.ai.model_call",
        %{
          "samen.ai.call_id" => "c-1",
          "samen.ai.prompt" => @canary,
          "samen.actor_id" => "actor-9"
        },
        fn -> {:ok, %{"samen.ai.completion_text" => @canary, "samen.ai.outcome" => "ok"}} end
      )

      [s] = spans()
      a = attrs(s)
      assert a["samen.ai.call_id"] == "c-1"
      assert a["samen.ai.outcome"] == "ok"
      refute inspect(a) =~ @canary
      refute Map.has_key?(a, "samen.actor_id")
      refute Map.has_key?(a, "samen.ai.prompt")
    end

    test "filter_model_call_attrs/1 keeps exactly the allowlist and strips the rest" do
      allowed = Samen.Tracer.model_call_allowed_attrs()
      input = Map.new(allowed, &{&1, 1}) |> Map.put("prompt", "x") |> Map.put(:atom_key, 2)
      out = Samen.Tracer.filter_model_call_attrs(input)
      assert Enum.sort(Map.keys(out)) == Enum.sort(allowed)
    end
  end

  # ---------------------------------------------------------------------------------------
  describe "trace code never changes a call's result" do
    test "RED: a trace that cannot be built never changes the completion result" do
      counter = :counters.new(1, [])

      fun = fn ->
        :counters.add(counter, 1, 1)
        {:ok, :untouched}
      end

      # A non-payload makes the emission raise; the call must still run exactly once and its
      # result must pass through untouched.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :untouched} = Trace.span(Raw, :complete, nil, %{}, %{org_id: @org}, fun)
        end)

      assert :counters.get(counter, 1) == 1
      assert log =~ "write=ai_model_call_trace"

      # CONTROL: a well-formed payload traces the same call.
      {:ok, payload} = Chokepoint.seal(:complete, ["x"])
      assert {:ok, :untouched} = Trace.span(Raw, :complete, payload, %{}, %{org_id: @org}, fun)
      assert :counters.get(counter, 1) == 2
      assert [_] = events(:stop)
    end

    test "RED: an exit whose reason embeds a canary reaches the caller unchanged and no event or span carries it" do
      alias Samen.AI.ModelCallTraceExitProvider, as: Exiter
      reason = {:timeout, {GenServer, :call, [self(), {:complete, @canary}, 5000]}}

      # CONTROL: the canary IS in the reason the caller gets, so the scans below are not vacuous.
      assert inspect(reason) =~ @canary
      assert catch_exit(Chokepoint.complete(Exiter, %{exit: reason}, :complete, ["p"], trace: %{org_id: @org})) == reason

      assert [{:trace, _, _, %{call_id: call_id}}] = events(:start)
      assert [{:trace, _, m, meta}] = events(:exception)
      assert meta.call_id == call_id and meta.exception_kind == :exit and meta.kind == :complete
      assert is_integer(m.duration)
      refute Map.has_key?(meta, :reason) or Map.has_key?(meta, :stacktrace)
      assert events(:stop) == []

      [s] = spans()
      dump = inspect({m, meta, attrs(s), span(s, :events), span(s, :status)}, limit: :infinity)
      refute dump =~ @canary, "the exit reason reached a trace"
      assert dump =~ "exception_exit", "non-vacuous: the span says the call raised"

      # A throw is the same, and the embed seam too.
      assert catch_throw(Chokepoint.complete(Exiter, %{throw: {:thrown, @canary}}, :complete, ["p"], trace: %{org_id: @org})) ==
               {:thrown, @canary}

      assert [{:trace, _, _, %{exception_kind: :throw}}] = events(:exception)
      assert catch_exit(Chokepoint.embed(Exiter, %{exit: reason}, ["p"], trace: %{org_id: @org})) == reason
      assert [{:trace, _, _, %{exception_kind: :exit, kind: :embed}}] = events(:exception)
    end

    test "an error raised by the call itself is re-raised, never swallowed or re-run" do
      counter = :counters.new(1, [])

      fun = fn ->
        :counters.add(counter, 1, 1)
        raise "boom"
      end

      {:ok, payload} = Chokepoint.seal(:complete, ["x"])
      assert_raise RuntimeError, "boom", fn -> Trace.span(Raw, :complete, payload, %{}, %{}, fun) end
      assert :counters.get(counter, 1) == 1
    end

    test "a raising telemetry handler does not change the result" do
      :telemetry.attach(
        {__MODULE__, :raiser},
        [:samen, :ai, :model_call, :stop],
        fn _, _, _, _ -> raise "handler down" end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, :raiser}) end)
      ExUnit.CaptureLog.capture_log(fn -> assert {:ok, %Completion{}} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], []) end)
    end

    test "a provider that raises is still normalized and traced as an error" do
      defmodule Raiser do
        @behaviour Samen.AI.Provider
        def complete(%MaskedPayload{}, _config), do: raise("provider down: secret")
        def embed(%MaskedPayload{}, _config), do: {:error, :not_implemented}
      end

      assert {:error, {:provider_error, Raiser}} = Chokepoint.complete(Raiser, %{}, :complete, ["p"], trace: %{org_id: @org})
      assert [{:trace, _, _, meta}] = events(:stop)
      assert meta.outcome == :error and meta.error_kind == :provider_error
    end
  end

  # ---------------------------------------------------------------------------------------
  describe "trace context" do
    test "context/1 keeps a valid org uuid and agent label and drops anything else" do
      assert Trace.context(%{org_id: @org, agent: "support.reply-2"}) == %{org_id: @org, agent: "support.reply-2"}
      assert Trace.context(%{org_id: "not-a-uuid", agent: "has space"}) == %{org_id: nil, agent: nil}
      assert Trace.context(%{org_id: nil, agent: String.duplicate("a", 101)}) == %{org_id: nil, agent: nil}
      assert Trace.context(%{org_id: 7, agent: :atom}) == %{org_id: nil, agent: nil}
      assert Trace.context(nil) == %{org_id: nil, agent: nil}
      assert Trace.context("junk") == %{org_id: nil, agent: nil}
      assert Trace.context(%{org_id: String.upcase(@org)}) == %{org_id: @org, agent: nil}
    end

    test "the trace context never enters the sealed payload" do
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], trace: %{org_id: @org, agent: "a.b"})
      [{:complete, sent}] = Provider.Fake.sent_payloads()
      refute inspect(sent, structs: false) =~ @org
      refute inspect(sent.meta) =~ "a.b"
    end

    test "Samen.AI.scope_org_id/1 reads the org off a scope, an actor map or a bare map" do
      assert Samen.AI.scope_org_id(scope(@org)) == @org
      assert Samen.AI.scope_org_id(%{actor: %{org_id: @org}}) == @org
      assert Samen.AI.scope_org_id(%{org_id: @org}) == @org
      assert Samen.AI.scope_org_id(%Samen.Scope{actor: %{id: "x"}}) == nil
      assert Samen.AI.scope_org_id(nil) == nil
    end

    test "Samen.AI.complete/4 puts the scope's org on the trace and a caller cannot forge it" do
      other = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
      assert {:ok, _} = Samen.AI.complete(scope(@org), ["hello"], %{}, trace: %{org_id: other, agent: "forged"})
      assert [{:trace, _, _, meta}] = events(:start)
      assert meta.org_id == @org
      assert meta.agent == nil
    end

    test "Samen.AI.embed/3 puts the scope's org on the trace" do
      assert {:ok, _} = Samen.AI.embed(scope(@org), "hello", trace: %{org_id: "forged"})
      assert [{:trace, _, _, %{org_id: @org, kind: :embed}}] = events(:start)
    end

    test "a system call (no org on the scope) is traced with a nil org" do
      assert {:ok, _} = Samen.AI.complete(%Samen.Scope{actor: nil}, ["hello"], %{})
      assert [{:trace, _, _, %{org_id: nil}}] = events(:start)
    end

    test "the embeddings plane traces its calls under the org of the vectors, not a caller option" do
      alias SamenCore.Support.EmbeddingsDomain.Article
      other = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
      id = Ash.UUID.generate()

      assert {:ok, _} =
               Samen.AI.Embeddings.embed_field(scope(@org), Article, id, :body, "some body text",
                 repo: SamenCore.TestRepo,
                 trace: %{org_id: other}
               )

      assert {:ok, _} = Samen.AI.Embeddings.search(scope(@org), "some body", repo: SamenCore.TestRepo)

      starts = events(:start)
      assert length(starts) == 2
      assert Enum.all?(starts, fn {:trace, _, _, meta} -> meta.org_id == @org and meta.kind == :embed end)
    end

    test "RED: the embeddings plane traces under the scope's org, ignoring an :org_id option; a scope-less job's explicit :org_id is used" do
      alias SamenCore.Support.EmbeddingsDomain.Article
      other = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
      id = Ash.UUID.generate()
      repo = SamenCore.TestRepo

      # With a scope, the scope's org is the trace's whatever `:org_id` says.
      assert {:ok, _} = Samen.AI.Embeddings.embed_field(scope(@org), Article, id, :body, "some body text", repo: repo, org_id: other)
      assert [{:trace, _, _, %{org_id: @org, kind: :embed}}] = events(:start)

      # CONTROL: with NO scope (the re-embed job's shape) the explicit org is used. `Trace.context/1` accepts it
      # only as a UUID (see its own test above); a non-UUID org cannot get this far, the vector's own insert refuses it.
      assert {:ok, _} = Samen.AI.Embeddings.embed_field(nil, Article, id, :body, "some body text", repo: repo, org_id: other)
      assert [{:trace, _, _, %{org_id: ^other}}] = events(:start)
    end

    test "the agent loop labels every call with the definition name, from the structure, not caller opts" do
      import Samen.AgentCase
      alias Samen.AI.Provider.Scripted
      Scripted.reset()
      Samen.AI.Agent.Breaker.reset()
      on_exit(fn -> Scripted.reset() end)

      script(final: "done")

      assert {:ok, %{answer: "done"}} =
               run_scripted(Samen.AI.ModelCallTraceAgent, scope(@org), "goal", trace_agent: "forged.label")

      starts = events(:start)
      assert starts != []

      for {:trace, _, _, meta} <- starts do
        assert meta.agent == "trace.agent"
        assert meta.org_id == @org
      end
    end

    test "RED: a caller-supplied trace_agent: on Samen.AI.complete/4 is ignored; CONTROL: the loop's own label reaches the trace" do
      assert {:ok, _} = Samen.AI.complete(scope(@org), ["hello"], %{}, trace_agent: "forged.label")
      assert [{:trace, _, _, %{agent: nil, org_id: @org}}] = events(:start)

      # Neither does the egress allowlist carry a label, so it cannot travel in the options at all.
      opts = Samen.AI.Agent.egress_opts([trace_agent: "forged"], [], [], agent: "real.agent")
      refute Keyword.has_key?(opts, :trace_agent)

      # CONTROL: inside the loop's private path the label reaches the trace, even beside a forged option ...
      assert {:ok, _} =
               Samen.AI.with_trace_agent("real.agent", fn ->
                 Samen.AI.complete(scope(@org), ["hello"], %{}, trace_agent: "forged.label")
               end)

      assert [{:trace, _, _, %{agent: "real.agent"}}] = events(:start)

      # ... it is validated like any label, and it is gone once the loop's call returns.
      assert {:ok, _} = Samen.AI.with_trace_agent("not a valid label!", fn -> Samen.AI.complete(scope(@org), ["hello"]) end)
      assert [{:trace, _, _, %{agent: nil}}] = events(:start)
      assert {:ok, _} = Samen.AI.complete(scope(@org), ["hello"])
      assert [{:trace, _, _, %{agent: nil}}] = events(:start)

      # It is restored (not cleared) around a nested use, and cleared when the function raises.
      assert catch_error(Samen.AI.with_trace_agent("outer.agent", fn -> raise "boom" end))
      assert {:ok, _} = Samen.AI.complete(scope(@org), ["hello"])
      assert [{:trace, _, _, %{agent: nil}}] = events(:start)
    end

    test "only Samen.AI.Agent calls Samen.AI.with_trace_agent/2" do
      root = Path.expand("../../..", __DIR__)

      callers =
        for app <- ~w(samen_core samen_web samen_anthropic driftwood pawchart demo),
            dir <- Samen.SourceScan.dirs(root, "#{app}/lib"),
            path <- Samen.SourceScan.files(dir, [".ex"]),
            Samen.SourceScan.read!(path) =~ "Samen.AI.with_trace_agent(",
            do: Path.relative_to(path, root)

      assert callers == ["samen_core/lib/samen/ai/agent.ex"]
    end

    test "the summarize call of a folding run is traced under the run's agent, never a caller's label" do
      import Samen.AgentCase
      alias Samen.AI.Provider.Scripted
      Scripted.reset()
      Samen.AI.Agent.Breaker.reset()
      on_exit(fn -> Scripted.reset() end)

      script(for _ <- 1..24, do: {:continue, "step"})

      result =
        run_scripted(Samen.AI.ModelCallTraceAgent, scope(@org), "goal",
          budgets: [max_turns: 4, context_cutoff_tokens: 1],
          trace_agent: "forged.label"
        )

      _run = assert_honest_exhaustion!(result)

      agents = for {:trace, _, _, meta} <- events(:start), do: meta.agent
      # Four turns, plus at least one summarize call: a fold really ran.
      assert length(agents) > 4
      assert Enum.uniq(agents) == ["trace.agent"]
    end
  end

  # ---------------------------------------------------------------------------------------
  describe "MaskedPayload.summary/1" do
    test "RED: grounding_keys names at most 16 snake_case atoms of at most 64 bytes, sorted" do
      many = for n <- 1..40, into: %{}, do: {String.to_atom("key_#{String.pad_leading(Integer.to_string(n), 2, "0")}"), n}
      odd = %{String.to_atom(String.duplicate("a", 65)) => 1, :"Has Space" => 1, :"UPPER" => 1, "binary" => 1, 7 => 1}
      {:ok, payload} = Chokepoint.seal(:complete, ["x"], grounding: Map.merge(many, odd))

      keys = MaskedPayload.summary(payload).grounding_keys
      assert length(keys) == 16
      assert keys == Enum.sort(keys)
      assert keys == for(n <- 1..16, do: String.to_atom("key_#{String.pad_leading(Integer.to_string(n), 2, "0")}"))
      assert Enum.all?(keys, &(Atom.to_string(&1) =~ ~r/\A[a-z][a-z0-9_]{0,63}\z/))

      # CONTROL: a 64-byte atom is named (the bound is inclusive) and the odd ones above are not.
      long = String.to_atom(String.duplicate("b", 64))
      {:ok, payload} = Chokepoint.seal(:complete, ["x"], grounding: %{long => 1, :"Has Space" => 1})
      assert MaskedPayload.summary(payload).grounding_keys == [long]
    end

    test "counts only, never text, and Inspect is built from it" do
      {:ok, payload} =
        Chokepoint.seal(:complete, ["secret text one", "secret text two"],
          grounding: %{:table => :accounts, :kind => :x, "tenant-chosen-key" => 1},
          system: ["system secret"],
          turns: [%{"role" => "user", "content" => [%{"type" => "text", "text" => "turn secret"}]}]
        )

      summary = MaskedPayload.summary(payload)

      assert summary == %{
               kind: :complete,
               segments: 2,
               system: 1,
               turns: 1,
               tools: 0,
               grounding_keys: [:kind, :table]
             }

      refute inspect(summary) =~ "secret"
      # A grounding key that is not an atom is not a code constant: it is never named.
      refute inspect(summary) =~ "tenant-chosen-key"

      assert inspect(payload) ==
               "#Samen.AI.MaskedPayload<kind: :complete, segments: 2 sealed, system: 1, turns: 1, tools: 0, grounding: [:kind, :table]>"
    end
  end
end
