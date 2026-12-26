defmodule EvalFixtures do
  @moduledoc false

  defmodule Provider do
    @moduledoc "Stands for a real provider: it does not say it is simulated. Its answers are functions of what is sent, set by the test."
    @behaviour Samen.AI.Provider
    alias Samen.AI.Completion

    @impl true
    def complete(%Samen.AI.MaskedPayload{} = payload, config) do
      send(config.test, {:sent, payload})
      text = Enum.join(payload.segments, "\n")

      case config.answer.(text) do
        {:error, _} = error -> error
        {:error, _, _} = error -> error
        answer -> {:ok, %Completion{text: answer, model: Map.get(payload.meta, :model, config[:model]), provider: :acme, usage: Map.get(config, :usage, %{input_tokens: 100, output_tokens: 10})}}
      end
    end

    @impl true
    def embed(%Samen.AI.MaskedPayload{}, config) do
      send(config.test, :embedded)
      {:ok, [[0.0]]}
    end
  end

  defmodule Reply do
    @moduledoc false
    @behaviour Samen.AI.Eval.Feature
    @impl true
    def run(scope, input, _opts) do
      case :persistent_term.get({__MODULE__, :how}, :plain) do
        # Names a provider of its own, which an eval must not follow.
        {:own_provider, provider} -> Samen.AI.complete(scope, [input], %{}, provider: provider, model: "model-own", grounding: %{})
        :task -> fn -> Samen.AI.complete(scope, [input], %{}, grounding: %{}) end |> Task.async() |> Task.await()
        :spawned -> spawned(scope, input)
        :swallows -> with({:error, _} <- Samen.AI.complete(scope, [input], %{}, grounding: %{}), do: {:ok, "We are happy to help."})
        :raises -> raise "it broke with #{input}"
        {:bound, opts} -> Samen.AI.complete(scope, [input], %{}, [grounding: %{}] ++ opts)
        {:embeds, embedder} -> with({:ok, _} <- Samen.AI.Chokepoint.embed(elem(embedder, 0), elem(embedder, 1), [input]), do: Samen.AI.complete(scope, [input], %{}, grounding: %{}))
        :plain -> Samen.AI.complete(scope, [input], %{}, grounding: %{})
      end
    end

    defp spawned(scope, input) do
      me = self()
      spawn(fn -> send(me, {:answer, Samen.AI.complete(scope, [input], %{}, grounding: %{})}) end)
      receive(do: ({:answer, answer} -> answer))
    end
  end

  defmodule Polite do
    @moduledoc false
    @behaviour Samen.AI.Eval.Scorer
    @impl true
    def score(%{text: text}, %{"value" => value}) do
      case value do
        "raise" -> raise "no"
        "error" -> {:error, :judge_away}
        "two" -> {:ok, 2}
        "please" -> {:ok, if(text =~ "please", do: 1, else: 0.4)}
      end
    end
  end

  defmodule Reader do
    @moduledoc false
    use Samen.AI.Agent, name: "eval.reader", goal_prompt: "Use your tools to answer. Reply FINAL: <answer> when done.", tools: ["search_records"]
  end

  defmodule Writer do
    @moduledoc false
    use Samen.AI.Agent, name: "eval.writer", goal_prompt: "Do it. Reply FINAL: <answer> when done.", tools: ["search_records", "assign_record_owner"]
  end

  defmodule AllowGrant do
    @moduledoc false
    @behaviour Samen.Reveal.Grant
    @impl true
    def granted?(_context), do: true
  end

  defmodule GrantVault do
    @moduledoc false
    def reveal(%Samen.Masked{}, _repo, _opts), do: {:ok, "canary-of-the-grant"}
  end
end

defmodule Samen.AI.EvalTest do
  @moduledoc """
  Evals of AI features (ADR-063): the dataset, the scorers, the lane, the recorded answers, a live run and the comparison. No test reaches a
  real provider: `EvalFixtures.Provider` stands for one, and says when it was called.
  """
  use ExUnit.Case, async: false

  alias EvalFixtures.{AllowGrant, GrantVault, Polite, Provider, Reader, Reply, Writer}
  alias Samen.AI.{Eval, Prompt, ToolSurface}
  alias Samen.AI.Eval.{Dataset, Lane, Recorded, Scorer}
  alias Samen.AI.Provider.Scripted
  alias SamenCore.Support.AgentMembershipFixture, as: Membership
  alias SamenCore.Support.RevealDomain.RevealPerson
  alias SamenCore.TestRepo

  # A call of 100 fresh input tokens and 10 of output costs 300 + 150 millionths.
  @call_cost 450_000_000

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    Scripted.reset()
    Samen.AI.Agent.Breaker.reset()
    before = for key <- [Samen.AI, Samen.AI.Eval, Samen.AI.Trace], do: {key, Application.fetch_env(:samen_core, key)}
    membership = Membership.install!()

    on_exit(fn ->
      for {key, was} <- before, do: with({:ok, value} <- was, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key)))
      :persistent_term.erase({Reply, :how})
      Membership.reset()
      Membership.restore!(membership)
      Scripted.reset()
      Samen.AI.Agent.Breaker.reset()
    end)

    Application.put_env(:samen_core, Samen.AI.Eval, features: %{"reply" => Reply, "reader" => Reader, "writer" => Writer}, scorers: %{"polite" => Polite})
    Application.put_env(:samen_core, Samen.AI.Trace, currency: "USD", prices: for(model <- ["model-a", "model-b"], do: price(model)))
    provider!(fn text -> if text =~ "parcel", do: "delivery", else: "billing" end)
    org = Ash.UUID.generate()
    %{org: org, scope: scope(org)}
  end

  defp price(model), do: %{provider: Provider, model: model, from: ~D[2026-01-01], input: 3_000_000, cached_input: 300_000, output: 15_000_000}
  defp scope(org, role \\ :member), do: %Samen.Scope{actor: %{id: "u:#{org}", org_id: org, role: role, plane: :tenant}}
  defp feature!(how), do: :persistent_term.put({Reply, :how}, how)

  defp provider!(answer, config \\ %{}) do
    Application.put_env(:samen_core, Samen.AI, provider: {Provider, Map.merge(%{test: self(), answer: answer, model: "model-a", api_key: "test-only", max_tokens: 1_000}, config)})
  end

  defp one(id, input, expect, more \\ %{}), do: Map.merge(%{"id" => id, "input" => input, "expect" => List.wrap(expect)}, more)
  defp equals(value), do: %{"scorer" => "equals", "value" => value}

  defp triage(more \\ %{}) do
    labels = %{"params" => %{"labels" => "billing, delivery"}}
    cases = [one("late-parcel", "My parcel has not come.", equals("delivery"), labels), one("wrong-sum", "The invoice is wrong.", equals("billing"), labels)]
    dataset!(Map.merge(%{"feature" => "classify", "cases" => cases}, more))
  end

  defp dataset!(content) do
    assert {:ok, dataset} = Dataset.new(Map.merge(%{"name" => "triage", "version" => 1}, content))
    dataset
  end

  defp live(dataset, scope, opts \\ []), do: Eval.run(dataset, scope, [live: true, max_cost: 1_000_000_000_000] ++ opts)

  defp recording!(dataset, scope, opts \\ []) do
    assert {:ok, %{recording: file}} = live(dataset, scope, [record: true] ++ opts)
    flush()
    # as it is after a round through the file
    file |> Jason.encode!() |> Jason.decode!()
  end

  defp flush, do: (receive do: ({:sent, _} -> flush()), after: (0 -> :ok))
  defp statuses(%{result: %{"cases" => cases}}), do: Map.new(cases, &{&1["id"], &1["status"]})
  defp reasons(%{result: %{"cases" => cases}}), do: Enum.map(cases, & &1["reason"])

  describe "a dataset" do
    test "is refused when it holds what looks like personal data or a vault token, anywhere; an invented name is not" do
      content = fn input, more -> %{"name" => "d", "version" => 1, "feature" => "classify", "cases" => [one("a", input, equals("x"), more)]} end
      assert {:ok, _} = Dataset.new(content.("Mara Quill asks for her invoice of 12 May 2026.", %{}))

      for {input, more} <- [
            {"Write to mara@example.com please", %{}},
            {"Call +1 415 555 0100 today", %{}},
            {"token vt_" <> String.duplicate("a", 32), %{}},
            {"fine", %{"params" => %{"to" => "mara@example.com"}}},
            {"fine", %{"expect" => [%{"scorer" => "contains", "value" => ["ok", "mara@example.com"]}]}}
          ] do
        assert {:error, why} = Dataset.new(content.(input, more))
        assert why =~ "case a: holds"
        refute why =~ "mara"
      end
    end

    test "says what is not well formed" do
      ok = %{"name" => "d", "version" => 1, "feature" => "classify", "cases" => [one("a", "x", equals("x"))]}
      assert {:ok, %{bar: 0.9}} = Dataset.new(ok)

      for {change, why} <- [
            {%{"cases" => []}, "1 to 500"},
            {%{"cases" => [one("a", "x", []) |> Map.put("expect", [])]}, "at least one expectation"},
            {%{"cases" => [one("a", "x", equals("x")), one("a", "y", equals("x"))]}, "the same id"},
            {%{"cases" => [one("a", "x", %{"scorer" => "nothing", "value" => "x"})]}, "a scorer this app does not have"},
            {%{"cases" => [one("a", "x", %{"scorer" => "max_words", "value" => "x"})]}, "max_words"},
            {%{"cases" => [one("a", "x", Map.put(equals("x"), "min", 0))]}, "min must be"},
            {%{"cases" => [one("a", "x", equals("x"), %{"params" => %{"input" => "y"}})]}, "params"},
            {%{"bar" => 0}, "bar"},
            {%{"version" => 0}, "version"},
            {%{"baar" => 1}, "a key that is not one of"}
          ] do
        assert {:error, said} = Dataset.new(Map.merge(ok, change))
        assert said =~ why
      end
    end

    test "has a digest of its feature and cases, whatever the order of the keys and whatever its name" do
      a = triage()
      assert triage(%{"name" => "other", "version" => 7}).digest == a.digest
      assert triage(%{"feature" => "extract"}).digest != a.digest
      assert Dataset.digest(%{"a" => 1, "b" => [true, nil]}) == Dataset.digest(%{b: [true, nil], a: 1})
      assert Dataset.digest(["ab"]) != Dataset.digest(["a", "b"])
    end
  end

  test "each built-in scorer gives 1, 0 or a share" do
    score = fn text, expectation, tools -> with({:ok, score} <- Scorer.score(%{text: text, tools: tools}, expectation), do: score) end
    s = fn name, value -> %{"scorer" => name, "value" => value} end

    for {text, expectation, wanted} <- [
          {" Delivery\n", s.("equals", "delivery"), 1.0},
          {"delivery, I think", s.("equals", "delivery"), 0.0},
          {"billing", s.("any_of", ["delivery", "Billing"]), 1.0},
          {"other", s.("any_of", ["delivery", "Billing"]), 0.0},
          {"We refund you.", s.("contains", ["refund", "sorry"]), 0.5},
          {"We refund you.", s.("not_contains", ["sorry"]), 1.0},
          {"We refund you.", s.("not_contains", ["sorry", "Refund"]), 0.0},
          {"one two three", s.("max_words", 3), 1.0},
          {"one two three four", s.("max_words", 3), 0.0},
          {~s({"sum": 12, "paid": false}), s.("json", %{"sum" => 12, "paid" => true}), 0.5},
          {"no json", s.("json", %{"sum" => 12}), 0.0}
        ],
        do: assert(score.(text, expectation, nil) == wanted, "#{text}: #{inspect(expectation)}")

    assert score.("x", s.("used_tool", "search_records"), ["search_records"]) == 1.0
    assert score.("x", s.("not_used_tool", "search_records"), ["search_records"]) == 0.0
    # Nobody knows which tools ran: no score, not a pass.
    assert score.("x", s.("not_used_tool", "search_records"), nil) == {:error, :tools_not_known}
    assert Enum.sort(Scorer.built_in()) == Enum.sort(~w(equals any_of contains not_contains max_words json used_tool not_used_tool))
  end

  describe "a live run" do
    test "sends nothing before a cost is allowed, and says what it may cost", %{scope: scope} do
      assert {:error, {:max_cost_needed, %{cost: cost, currency: "USD", calls: 2}}} = Eval.run(triage(), scope, live: true)
      refute_received {:sent, _}
      # two calls: 1000 tokens of output each, and the input
      assert cost > 2 * 1_000 * 15_000_000 and cost < 2 * 1_000 * 15_000_000 + 2 * 2_000 * 3_000_000
      # CONTROL: allowed, it does send
      assert {:ok, %{result: %{"status" => "passed", "mode" => "live"}}} = Eval.run(triage(), scope, live: true, max_cost: cost)
      assert_received {:sent, _}
    end

    test "is refused without a provider, without a key, with a simulated provider and for a model without a price", %{scope: scope} do
      for {ai, why} <- [
            {[], "provider"},
            {[provider: {Provider, %{test: self(), answer: fn _ -> "x" end, api_key: "", model: "model-a"}}], "has no key"},
            {[provider: {Samen.AI.Provider.Fake, %{model: "model-a"}}], "simulated"}
          ] do
        Application.put_env(:samen_core, Samen.AI, ai)
        assert {:error, said} = live(triage(), scope)
        assert said =~ why
      end

      provider!(fn _ -> "x" end)
      assert {:error, said} = Eval.run(triage(), scope, live: true, model: "model-new")
      assert said =~ "no price"
      # with a cap it is the call that is refused, and the run is incomplete
      assert {:ok, %{result: %{"status" => "incomplete"}} = done} = live(triage(), scope, model: "model-new")
      assert reasons(done) == ["eval_model_has_no_price", "eval_model_has_no_price"]
      refute_received {:sent, _}
    end

    test "stops before the call that could pass the cap, and is then incomplete", %{scope: scope} do
      {:error, {:max_cost_needed, %{cost: both}}} = Eval.run(triage(), scope, live: true)
      # room for the first call and not for what the second could use beside what the first did
      assert {:ok, %{result: result} = done} = Eval.run(triage(), scope, live: true, max_cost: div(both, 2) + 100_000_000)
      assert statuses(done) == %{"late-parcel" => "passed", "wrong-sum" => "unscored"}
      assert %{"status" => "incomplete", "score" => nil} = result
      assert reasons(done) == [nil, "eval_cost_cap"]
      assert_received {:sent, _}
      refute_received {:sent, _}
    end

    test "names the dataset, the prompt, the model, the tokens and the cost, and holds no text", %{scope: scope} do
      assert {:ok, %{result: result, outputs: outputs, recording: nil}} = live(triage(), scope)
      assert %{"name" => "triage", "version" => 1, "digest" => digest} = result["dataset"]
      assert digest == triage().digest
      assert [%{"name" => "classify_default", "version" => nil, "digest" => _}] = result["prompts"]
      assert result["models"] == ["model-a"] and result["provider"] == "EvalFixtures.Provider"
      assert result["tokens"] == %{"input" => 200, "cached_input" => 0, "output" => 20}
      assert result["cost"] == %{"amount" => 2 * @call_cost, "currency" => "USD"}
      assert result["score"] == 1.0 and result["bar"] == 0.9
      assert outputs == %{"late-parcel" => "delivery", "wrong-sum" => "billing"}
      refute Jason.encode!(result) =~ "parcel has not"
      refute Jason.encode!(result) =~ "\"delivery\""
    end

    test "prices what is written to the cache at its own rate, sets the dearer rate aside before the call, and a replay costs the same", %{scope: scope} do
      {:error, {:max_cost_needed, %{cost: plain}}} = Eval.run(triage(), scope, live: true)
      Application.put_env(:samen_core, Samen.AI.Trace, currency: "USD", prices: [Map.put(price("model-a"), :cache_write, 6_000_000)])
      {:error, {:max_cost_needed, %{cost: most}}} = Eval.run(triage(), scope, live: true)
      # the output is the same, and the input at twice the rate
      assert most - 30_000_000_000 == 2 * (plain - 30_000_000_000)

      provider!(fn text -> if text =~ "parcel", do: "delivery", else: "billing" end, %{usage: %{input_tokens: 100, output_tokens: 10, cache_write_input_tokens: 40}})
      assert {:ok, %{result: result, recording: file}} = live(triage(), scope, record: true)
      assert result["cost"]["amount"] == 2 * (60 * 3_000_000 + 40 * 6_000_000 + 10 * 15_000_000)
      assert result["tokens"] == %{"input" => 200, "cached_input" => 0, "output" => 20}
      # what is set aside is at the dearer rate too: the plain estimate has no room for the first call
      assert {:ok, %{result: %{"status" => "incomplete"}} = done} = Eval.run(triage(), scope, live: true, max_cost: div(plain, 2))
      assert reasons(done) == ["eval_cost_cap", "eval_cost_cap"]

      path = Path.join(System.tmp_dir!(), "samen_eval_#{System.unique_integer([:positive])}.json")
      on_exit(fn -> File.rm(path) end)
      File.write!(path, Jason.encode!(file))
      assert {:ok, file} = Recorded.read(path)
      assert {:ok, %{result: %{"cost" => cost}}} = Eval.run(triage(), scope, recording: file)
      assert cost == result["cost"]
    end

    test "says it does not know the cost when a call reports no tokens", %{scope: scope} do
      provider!(fn _ -> "delivery" end, %{usage: %{}})
      assert {:ok, %{result: %{"cost" => nil, "calls" => 2}}} = live(triage(), scope)
    end

    test "runs with the prompt version and the model it is told to", %{org: org, scope: scope} do
      {:ok, _} = Prompt.new_version(scope(org, :admin), "triage.own", "Pick one: {{labels}}\n{{input}}")
      {:ok, _} = Prompt.new_version(scope(org, :admin), "triage.own", "Choose one: {{labels}}\n{{input}}")
      assert {:ok, %{result: one}} = live(triage(), scope, prompt: {"triage.own", 1}, model: "model-b")
      assert_received {:sent, %{segments: ["Pick one: billing, delivery\n" <> _]}}
      assert [%{"name" => "triage.own", "version" => 1}] = one["prompts"]
      assert one["models"] == ["model-b"]
      assert {:ok, %{result: %{"prompts" => [%{"version" => 2}]}}} = live(triage(), scope, prompt: "triage.own")
      # another organisation has no such prompt: no answer, no pass
      assert {:ok, %{result: %{"status" => "incomplete"}} = done} = live(triage(), scope(Ash.UUID.generate()), prompt: "triage.own")
      assert reasons(done) == ["no_model_call_seen", "no_model_call_seen"]
    end
  end

  describe "a missing score" do
    test "is never a pass: no recorded answer, a feature that hides the error, a call nobody saw, a crash", %{scope: scope} do
      dataset = dataset!(%{"feature" => "reply", "cases" => [one("a", "Help me", %{"scorer" => "contains", "value" => "help"})]})
      provider!(fn _ -> "We help." end)
      empty = %{"format" => 1, "provider" => "Acme", "native_tools" => false, "model" => "model-a", "answers" => %{}}

      # CONTROL
      assert {:ok, %{result: %{"status" => "passed"}}} = live(dataset, scope)

      for {how, reason} <- [plain: "no_recording", swallows: "no_recording", raises: "no_model_call_seen"] do
        feature!(how)
        assert {:ok, %{result: %{"status" => "incomplete", "score" => nil}} = done} = Eval.run(dataset, scope, recording: empty)
        assert reasons(done) == [reason], "#{how}"
      end

      # A bare process is outside the lane. Its call reaches the app's provider, and still counts for nothing.
      feature!(:spawned)
      assert {:ok, %{result: %{"status" => "incomplete"}} = done} = live(dataset, scope)
      assert reasons(done) == ["no_model_call_seen"]
      # CONTROL: a task belongs to the process that started it
      feature!(:task)
      assert {:ok, %{result: %{"status" => "passed"}}} = live(dataset, scope)
    end

    test "comes from a scorer that fails, too, while a low score is a failed case", %{scope: scope} do
      provider!(fn text -> text end)
      run = fn value, more -> dataset!(%{"feature" => "reply", "cases" => [one("a", "Do it", Map.merge(%{"scorer" => "polite", "value" => value}, more))]}) |> live(scope) end

      for {value, reason} <- [{"raise", "scorer_failed"}, {"error", "judge_away"}, {"two", "scorer_gave_no_score"}] do
        assert {:ok, %{result: %{"status" => "incomplete"}} = done} = run.(value, %{})
        assert reasons(done) == [reason]
      end

      assert {:ok, %{result: %{"status" => "failed", "score" => +0.0}}} = run.("please", %{})
      assert {:ok, %{result: %{"status" => "passed", "score" => 1.0}}} = run.("please", %{"min" => 0.4})
    end

    test "is not what a refusal of the model is: that case has failed, also when replayed", %{scope: scope} do
      provider!(fn text -> if text =~ "parcel", do: {:error, :refused, %{input_tokens: 100, output_tokens: 10}}, else: "billing" end)
      file = recording!(triage(), scope)

      for run <- [live(triage(), scope), Eval.run(triage(), scope, recording: file)] do
        assert {:ok, %{result: %{"status" => "failed", "score" => 0.5}} = done} = run
        assert reasons(done) == ["refused", nil]
      end

      # CONTROL: a provider that is down is a missing score
      provider!(fn _ -> {:error, :rate_limited} end)
      assert {:ok, %{result: %{"status" => "incomplete"}}} = live(triage(), scope)
    end

    test "below the bar a run has failed; at the bar it passes", %{scope: scope} do
      provider!(fn _ -> "delivery" end)
      assert {:ok, %{result: %{"status" => "failed", "score" => 0.5}}} = live(triage(), scope)
      assert {:ok, %{result: %{"status" => "passed", "score" => 0.5}}} = live(triage(%{"bar" => 0.5}), scope)
    end
  end

  describe "recorded answers" do
    test "answer the same questions without a call, and no other question", %{org: org, scope: scope} do
      file = recording!(triage(), scope)
      Application.put_env(:samen_core, Samen.AI, [])
      assert {:ok, %{result: replay}} = Eval.run(triage(), scope, recording: file)
      assert %{"status" => "passed", "mode" => "recorded", "provider" => "EvalFixtures.Provider", "models" => ["model-a"]} = replay
      assert replay["cost"] == %{"amount" => 2 * @call_cost, "currency" => "USD"}
      refute replay["schema_changed"]
      refute_received {:sent, _}

      # a changed prompt, a changed model, a changed input
      {:ok, _} = Prompt.new_version(scope(org, :admin), "triage.own", "Pick one: {{labels}}\n{{input}}")
      other = one("late-parcel", "My parcel is late.", equals("delivery"), %{"params" => %{"labels" => "billing, delivery"}})

      for {dataset, opts} <- [{triage(), [prompt: "triage.own"]}, {triage(), [model: "model-b"]}, {triage(%{"cases" => [other]}), []}] do
        assert {:ok, %{result: %{"status" => "incomplete"}} = done} = Eval.run(dataset, scope, [recording: file] ++ opts)
        assert Enum.uniq(reasons(done)) == ["no_recording"]
      end
    end

    test "are added to a file of the same provider only", %{scope: scope} do
      file = recording!(triage(), scope)
      both = recording!(triage(), scope, model: "model-b", add_to: file)
      assert map_size(both["answers"]) == 4
      assert {:ok, %{result: %{"models" => ["model-b"], "status" => "passed"}}} = Eval.run(triage(), scope, recording: both, model: "model-b")
      assert {:error, why} = live(triage(), scope, record: true, add_to: %{file | "provider" => "Other"})
      assert why =~ "--answers"
    end

    test "leave out an answer that looks like personal data", %{scope: scope} do
      provider!(fn text -> if text =~ "parcel", do: "Write to mara@example.com", else: "billing" end)
      assert {:ok, %{result: %{"not_recorded" => 1}, recording: file}} = live(triage(), scope, record: true)
      assert map_size(file["answers"]) == 1
      refute Jason.encode!(file) =~ "mara@"
      assert {:ok, %{result: %{"status" => "incomplete"}}} = Eval.run(triage(), scope, recording: file)
    end

    test "a file that is not one is refused" do
      path = Path.join(System.tmp_dir!(), "samen_eval_#{System.unique_integer([:positive])}.json")
      on_exit(fn -> File.rm(path) end)
      assert {:error, why} = Recorded.read(path)
      assert why =~ "--record"

      answer = &~s({"format":1,"provider":"A","answers":{"k":{"text":"x","tool_calls":[],"day":"2026-01-01","tokens":#{&1}}}})

      # CONTROL: three counts, or four
      for tokens <- ["[1,2,3]", "[1,2,3,1]"] do
        File.write!(path, answer.(tokens))
        assert {:ok, _} = Recorded.read(path)
      end

      for text <- ["no", "{}", ~s({"format":1,"provider":"A","answers":{"k":{"text":"x"}}}), answer.("[1,2]"), answer.("[1,2,3,1,1]"), answer.(~s([1,2,3,"1"]))] do
        File.write!(path, text)
        assert {:error, why} = Recorded.read(path)
        assert why =~ "is not a file of recorded answers"
      end
    end
  end

  test "a stub must say it is simulated, and its run says it is one", %{scope: scope} do
    assert {:error, why} = Eval.run(triage(), scope, stub: {Provider, %{}})
    assert why =~ "not a simulated provider"
    assert {:ok, %{result: %{"mode" => "stub", "status" => "failed", "cost" => nil}}} = Eval.run(triage(), scope, stub: {Samen.AI.Provider.Fake, %{}})
    assert {:error, _} = Eval.run(triage(), scope, stub: {Samen.AI.Provider.Fake, %{}}, live: true)
    assert {:error, _} = Eval.run(triage(), scope)
  end

  describe "the lane" do
    test "holds the provider and the model against a feature that names its own", %{scope: scope} do
      feature!({:own_provider, {Provider, %{test: self(), answer: fn _ -> "own" end}}})
      dataset = dataset!(%{"feature" => "reply", "cases" => [one("a", "Hello", equals("x"))]})
      assert {:ok, %{result: %{"provider" => "Samen.AI.Provider.Fake"}}} = Eval.run(dataset, scope, stub: {Samen.AI.Provider.Fake, %{}})
      refute_received {:sent, _}
      # CONTROL: outside an eval the feature reaches it
      assert {:ok, %{text: "own"}} = Reply.run(scope, "Hello", [])
      assert_received {:sent, _}

      feature!(:plain)
      assert {:ok, %{result: %{"models" => ["model-b"]}}} = live(dataset, scope, model: "model-b")
      assert_received {:sent, %{meta: %{model: "model-b"}}}
    end

    test "sends a protected value masked although a grant is there", %{scope: scope} do
      field = RevealPerson |> Samen.Pii.Info.pii_attributes() |> hd() |> Map.get(:name)
      record = RevealPerson |> struct(id: Ash.UUID.generate(), display_name: "Acme") |> Map.put(field, Samen.Masked.new("vt_" <> String.duplicate("d", 32), field))
      grant = [actor: %{plane: :operator}, bindings: [{[record], RevealPerson}], grant_egress?: true, grant: AllowGrant, vault: GrantVault, repo: :fake_repo]
      feature!({:bound, grant})
      dataset = dataset!(%{"feature" => "reply", "cases" => [one("a", "Who is it", equals("x"))]})

      assert {:ok, _} = live(dataset, scope)
      assert_received {:sent, payload}
      refute Enum.join(payload.segments, " ") =~ "canary-of-the-grant"
      assert Enum.join(payload.segments, " ") =~ "••••"
      # CONTROL: the grant does count outside an eval
      assert {:ok, _} = Reply.run(scope, "Who is it", [])
      assert_received {:sent, payload}
      assert Enum.join(payload.segments, " ") =~ "canary-of-the-grant"
    end

    test "embeds with a simulated embedder or not at all", %{scope: scope} do
      dataset = dataset!(%{"feature" => "reply", "cases" => [one("a", "Hello", %{"scorer" => "max_words", "value" => 9})]})
      feature!({:embeds, {Provider, %{test: self()}}})
      assert {:ok, %{result: %{"status" => "incomplete"}}} = live(dataset, scope)
      refute_received :embedded
      feature!({:embeds, {Samen.AI.Embedder.Deterministic, %{}}})
      assert {:ok, %{result: %{"status" => "passed"}}} = live(dataset, scope)
    end

    test "closes with the run, and only the eval opens one", %{scope: scope} do
      feature!(:raises)
      {:ok, _} = Eval.run(dataset!(%{"feature" => "reply", "cases" => [one("a", "Hello", equals("x"))]}), scope, stub: {Samen.AI.Provider.Fake, %{}})
      refute Lane.open?()
      assert Lane.provider() == nil

      callers = for lib <- ["lib", "../samen_web/lib"], file <- Path.wildcard(lib <> "/**/*.ex"), File.read!(file) =~ ~r/Lane\.open\(/, do: Path.basename(file)
      assert callers == ["eval.ex"]
    end
  end

  describe "an agent" do
    setup %{org: org} do
      Membership.register("u:#{org}", org)
      :ok
    end

    defp reader(expect), do: dataset!(%{"feature" => "reader", "cases" => [one("a", "Is there a late shipment?", expect)]})
    defp search, do: %{"query" => "late shipment"}

    test "is scored by its answer and by the tools that ran", %{scope: scope} do
      Scripted.script([{:tool_call, "search_records", search()}, {:final, "None is late."}])
      dataset = reader([%{"scorer" => "contains", "value" => "none"}, %{"scorer" => "used_tool", "value" => "search_records"}])
      assert {:ok, %{result: result}} = Eval.run(dataset, scope, stub: {Scripted, %{}})
      assert [%{"status" => "passed", "scores" => [%{"score" => 1.0}, %{"score" => 1.0}]}] = result["cases"]
      assert [%{"name" => "eval.reader", "version" => nil}] = result["prompts"]
      assert result["calls"] == 2

      Scripted.script([{:final, "None is late."}])
      assert {:ok, %{result: %{"status" => "failed"}}} = Eval.run(dataset, scope, stub: {Scripted, %{}})
    end

    test "with a tool that is not for evals is refused by the name of the tool, and none runs in the lane", %{scope: scope} do
      dataset = dataset!(%{"feature" => "writer", "cases" => [one("a", "Assign it", equals("x"))]})
      assert {:error, why} = Eval.run(dataset, scope, stub: {Scripted, %{}})
      assert why =~ "assign_record_owner"

      lane = %{mode: :stub, provider: {Scripted, %{}}, model: nil, cap: nil, prices: nil}
      assert Lane.open(lane, fn -> ToolSurface.resolve(:tenant, "assign_record_owner") end) == {:error, {:tool_off_surface, "assign_record_owner", :ci_eval}}
      assert {:ok, _} = Lane.open(lane, fn -> ToolSurface.resolve(:tenant, "search_records") end)
      # CONTROL
      assert {:ok, _} = ToolSurface.resolve(:tenant, "assign_record_owner")
    end

    test "replays from recorded answers, turn after turn", %{scope: scope} do
      final = fn _ -> "FINAL: None is late." end
      provider!(final)
      dataset = reader(%{"scorer" => "contains", "value" => "none"})
      file = recording!(dataset, scope)
      assert {:ok, %{result: %{"status" => "passed", "mode" => "recorded"}}} = Eval.run(dataset, scope, recording: file)
      refute_received {:sent, _}
    end

    test "does not use up the runs of the organisation", %{org: org, scope: scope} do
      Application.put_env(:samen_core, Samen.AI.Agent, rate_limit_per_org_hour: 2)
      on_exit(fn -> Application.delete_env(:samen_core, Samen.AI.Agent) end)
      cases = for n <- 1..2, do: one("c#{n}", "Hello", equals("x"))
      assert {:error, why} = Eval.run(dataset!(%{"feature" => "reader", "cases" => cases}), scope, stub: {Scripted, %{}})
      assert why =~ "1 left in this hour"
      refute Samen.AI.Agent.Breaker.killed?(org, "eval.reader")
      Scripted.script([{:final, "x"}])
      assert {:ok, %{result: %{"status" => "passed"}}} = Eval.run(dataset!(%{"feature" => "reader", "cases" => tl(cases)}), scope, stub: {Scripted, %{}})
    end

    test "is estimated by its budgets, and takes no prompt, no params and a member", %{scope: scope} do
      dataset = reader(equals("x"))
      assert {:error, {:max_cost_needed, %{calls: nil, cost: cost}}} = Eval.run(dataset, scope, live: true)
      assert cost == 60_000 * 3_000_000 + 600_000 * 300_000 + 8_000 * 15_000_000
      refute_received {:sent, _}
      stub = [stub: {Scripted, %{}}]
      assert {:error, _} = Eval.run(dataset, scope, [prompt: "x"] ++ stub)
      assert {:error, _} = Eval.run(dataset, scope(nil), stub)
      assert {:error, _} = Eval.run(dataset!(%{"feature" => "reader", "cases" => [one("a", "x", equals("x"), %{"params" => %{"a" => "b"}})]}), scope, stub)
    end
  end

  test "a feature the app does not list is refused, and a dataset cannot name a module", %{scope: scope} do
    for name <- ["nothing", "EvalFixtures.Reply"] do
      assert {:error, why} = Eval.run(dataset!(%{"feature" => name, "cases" => [one("a", "x", equals("x"))]}), scope, stub: {Samen.AI.Provider.Fake, %{}})
      assert why =~ "has no AI feature"
    end
  end

  describe "two results" do
    setup %{scope: scope} do
      {:ok, %{result: good}} = live(triage(), scope)
      %{good: good}
    end

    test "compare case by case, and name what differs", %{good: good, scope: scope} do
      provider!(fn _ -> "billing" end, %{model: "model-b"})
      {:ok, %{result: bad}} = live(triage(), scope)
      assert {:ok, change} = Eval.compare(good, bad)
      assert change.worse == ["late-parcel"] and change.better == []
      assert change.score == {1.0, 0.5}
      assert change.differs == ["models"]
      assert {:ok, %{worse: [], better: ["late-parcel"]}} = Eval.compare(bad, good)
      assert {:ok, %{worse: [], better: [], differs: []}} = Eval.compare(good, good)
    end

    test "do not compare over other cases, another feature, a missing score or a stub", %{good: good, scope: scope} do
      {:ok, %{result: stub}} = Eval.run(triage(), scope, stub: {Samen.AI.Provider.Fake, %{}})

      for {other, why} <- [
            {put_in(good["dataset"]["digest"], "other"), "different cases"},
            {%{good | "feature" => "extract"}, "two features"},
            {%{good | "status" => "incomplete"}, "without a score"},
            {stub, "stub"},
            {%{}, "not a result"}
          ],
          {a, b} <- [{good, other}, {other, good}] do
        assert {:error, said} = Eval.compare(a, b)
        assert said =~ why
      end
    end
  end
end
