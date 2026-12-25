defmodule Samen.AI.EvalTaskTest do
  @moduledoc "`mix samen.ai.eval` and `mix samen.ai.eval.compare` (ADR-063 §6): what they send, what they write and when they end with status 1."
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Ai.Eval, as: Task
  alias Mix.Tasks.Samen.Ai.Eval.Compare
  alias Samen.AI.{EvalDataset, Prompt}
  alias SamenCore.Support.AgentMembershipFixture, as: Membership
  alias SamenCore.TestRepo

  defmodule Provider do
    @moduledoc false
    @behaviour Samen.AI.Provider
    @impl true
    def complete(%Samen.AI.MaskedPayload{} = payload, config) do
      send(config.test, :sent)
      text = if Enum.join(payload.segments) =~ "parcel", do: config[:parcel] || "delivery", else: "billing"
      {:ok, %Samen.AI.Completion{text: text, model: Map.get(payload.meta, :model, config.model), provider: :acme, usage: %{input_tokens: 100, output_tokens: 10}}}
    end

    @impl true
    def embed(_payload, _config), do: {:error, :not_implemented}
  end

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    before = for key <- [Samen.AI, Samen.AI.Eval, Samen.AI.Trace], do: {key, Application.fetch_env(:samen_core, key)}
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    membership = Membership.install!()
    dir = Path.join(System.tmp_dir!(), "samen_eval_task_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      Mix.shell(shell)
      File.rm_rf!(dir)
      Membership.reset()
      Membership.restore!(membership)
      for {key, was} <- before, do: with({:ok, value} <- was, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key)))
    end)

    provider!()
    price = %{provider: Provider, model: "model-a", from: ~D[2026-01-01], input: 3_000_000, cached_input: 300_000, output: 15_000_000}
    Application.put_env(:samen_core, Samen.AI.Trace, currency: "USD", prices: [price, %{price | model: "model-b"}])
    file = Path.join(dir, "triage.json")
    File.write!(file, Jason.encode!(content()))
    %{dir: dir, source: file, answers: Path.join(dir, "triage.answers.json")}
  end

  defp provider!(more \\ %{}), do: Application.put_env(:samen_core, Samen.AI, provider: {Provider, Map.merge(%{test: self(), model: "model-a", api_key: "test-only", max_tokens: 1_000}, more)})

  defp content do
    params = %{"labels" => "billing, delivery"}
    one = fn id, input, value -> %{"id" => id, "input" => input, "params" => params, "expect" => [%{"scorer" => "equals", "value" => value}]} end
    %{"name" => "triage", "version" => 3, "feature" => "classify", "cases" => [one.("late", "My parcel has not come.", "delivery"), one.("sum", "The invoice is wrong.", "billing")]}
  end

  defp said(lines \\ []), do: (receive do: ({:mix_shell, :info, [line]} -> said([line | lines])), after: (0 -> lines |> Enum.reverse() |> Enum.join("\n")))

  test "a live run shows the cost first and sends nothing; with a cap it records, and CI then needs neither key nor call", c do
    Task.run([c.source, "--live"])
    assert said() =~ ~r/Nothing was sent. The run may cost up to about 0\.03\d\d USD for 2 calls/
    refute_received :sent

    Task.run([c.source, "--live", "--max-cost", "0.50", "--record"])
    assert said() =~ "PASSED: 1.0 of the cases, the bar is 0.9"
    assert_received :sent
    assert_received :sent
    refute_received :sent

    # no provider at all, as in CI
    Application.delete_env(:samen_core, Samen.AI)
    out = Path.join(c.dir, "result.json")
    Task.run([c.source, "--out", out])
    text = said()
    assert text =~ "triage version 3" and text =~ "Recorded answers: Samen.AI.EvalTaskTest.Provider, model-a" and text =~ "prompt classify_default"
    refute_received :sent
    assert %{"status" => "passed", "dataset" => %{"version" => 3}} = out |> File.read!() |> Jason.decode!()

    # the same content is the same file
    before = File.read!(c.answers)
    provider!()
    Task.run([c.source, "--live", "--max-cost", "0.50", "--record"])
    assert File.read!(c.answers) == before
  end

  test "the run ends with status 1 under the bar and when a score is missing, and shows an answer only when asked", c do
    provider!(%{parcel: "a strange answer"})
    assert_raise Mix.Error, ~r/FAILED: 0.5 of the cases passed, the bar is 0.9/, fn -> Task.run([c.source, "--live", "--max-cost", "1"]) end
    refute said() =~ "a strange answer"
    assert_raise Mix.Error, fn -> Task.run([c.source, "--live", "--max-cost", "1", "--show-output"]) end
    assert said() =~ "a strange answer"

    assert_raise Mix.Error, ~r/no recorded answers/, fn -> Task.run([c.source]) end
    provider!()
    Task.run([c.source, "--live", "--max-cost", "1", "--record"])
    assert_raise Mix.Error, ~r/INCOMPLETE/, fn -> Task.run([c.source, "--model", "model-b"]) end
  end

  test "without --live the app's provider is taken away, and a key that is missing refuses a live run", c do
    Application.put_env(:samen_core, Samen.AI.Eval, stub: {Samen.AI.Provider.Fake, %{}})
    assert_raise Mix.Error, ~r/FAILED/, fn -> Task.run([c.source, "--stub"]) end
    assert said() =~ "SIMULATED answers"
    assert Application.get_env(:samen_core, Samen.AI)[:provider] == nil
    assert_raise Mix.Error, ~r/provider/, fn -> Task.run([c.source, "--live"]) end
    provider!(%{api_key: ""})
    assert_raise Mix.Error, ~r/has no key/, fn -> Task.run([c.source, "--live", "--max-cost", "1"]) end
    refute_received :sent
  end

  test "a stored dataset and a prompt are read as the member named", c do
    org = Ash.UUID.generate()
    admin = %Samen.Scope{actor: %{id: "ada", org_id: org, role: :admin, plane: :tenant}}
    Membership.register("mo", org, :member)
    {:ok, _} = EvalDataset.new_version(admin, content())
    {:ok, _} = Prompt.new_version(admin, "triage.own", "Pick one: {{labels}}\n{{input}}")
    who = ["--org", org, "--user", "mo"]

    Task.run(["--dataset", "triage", "--live", "--max-cost", "1", "--prompt", "triage.own@1", "--record", "--answers", c.answers] ++ who)
    text = said()
    assert text =~ "triage version 1" and text =~ "prompt triage.own version 1"
    Task.run(["--dataset", "triage@1", "--prompt", "triage.own", "--answers", c.answers] ++ who)

    for {args, why} <- [
          {["--dataset", "triage@2", "--answers", c.answers] ++ who, ~r/no such dataset/},
          {["--dataset", "triage", "--answers", c.answers, "--org", org, "--user", "eve"], ~r/not an active member/},
          {["--dataset", "triage"] ++ who, ~r/--answers/},
          {["--dataset", "triage"], ~r/--org/},
          {[c.source, "--org", org], ~r/go together/},
          {[c.source, "--dataset", "triage"] ++ who, ~r/one dataset/},
          {[c.source, "--record"], ~r/--live/},
          {[c.source, "--live", "--record"], ~r/--max-cost/},
          {[c.source, "--live", "--max-cost", "-1"], ~r/above 0/},
          {[c.source, "--live", "--stub"], ~r/exclude/},
          {[c.source, "--prompt", "a@b"] ++ who, ~r/a version is a number/},
          {[c.source, "--liev"], ~r/unknown flag/}
        ],
        do: assert_raise(Mix.Error, why, fn -> Task.run(args) end)
  end

  test "the comparison names what differs, and with --no-worse ends with status 1 when a case got worse", c do
    [a, b] = for name <- ["a", "b"], do: Path.join(c.dir, name <> ".json")
    Task.run([c.source, "--live", "--max-cost", "1", "--out", a])
    provider!(%{parcel: "other"})
    assert_raise Mix.Error, fn -> Task.run([c.source, "--live", "--max-cost", "1", "--model", "model-b", "--out", b]) end
    said()

    Compare.run([a, b])
    text = said()
    assert text =~ "score 1.0 -> 0.5" and text =~ "differs: the model" and text =~ "worse   late"
    assert text =~ "cost 0.0009 USD -> 0.0009 USD"
    assert_raise Mix.Error, ~r/1 cases passed before/, fn -> Compare.run([a, b, "--no-worse"]) end
    Compare.run([b, a, "--no-worse"])
    assert_raise Mix.Error, ~r/two results/, fn -> Compare.run([a]) end
    assert_raise Mix.Error, ~r/not a result/, fn -> Compare.run([a, c.source]) end
  end
end
