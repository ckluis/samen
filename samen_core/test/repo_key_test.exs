defmodule Samen.RepoKeyTest do
  @moduledoc """
  One repo key (`config :samen_core, :repo`): what each part of the framework reads, in which order, at compile time
  (`Samen.Repo.compiled!/1`) and at run time (`Samen.Repo.configured/1`), and what a build without any key says.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Doctor

  defmodule AppRepo do
  end

  defmodule OtherRepo do
  end

  @part_keys ~w(tnt_record_repo samen_ai_support_reply_draft_repo samen_ai_prompt_repo samen_ai_model_call_repo samen_ai_eval_dataset_repo
                samen_ai_agent_run_repo
                samen_ai_agent_turn_repo samen_ai_agent_kill_repo samen_ai_agent_fold_source_repo samen_replay_repo)a
  @runtime_keys ~w(vault_repo verify_repo reveal_grant_repo non_pii_repo impersonation_repo audit_chain_repo operator_suspension_repo
                   query_budget_ledger_repo aud_event_repo webhook_repo marketing_repo support_sla_breach_repo break_glass_anchor_repo)a

  setup do
    keys = [:repo | @part_keys ++ @runtime_keys]
    before = for key <- keys, do: {key, Application.fetch_env(:samen_core, key)}
    for key <- keys, do: Application.delete_env(:samen_core, key)

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, repo} -> Application.put_env(:samen_core, key, repo)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)
  end

  defp put(pairs), do: for({key, repo} <- pairs, do: Application.put_env(:samen_core, key, repo))

  # what a resource of the framework does with its `repo(...)` line, compiled now, against the config of this moment
  defp compile(key) do
    name = "Samen.RepoKeyTest.Compiled#{System.unique_integer([:positive])}"

    [{module, _}] =
      Code.compile_string("""
      defmodule #{name} do
        require Samen.Repo
        def repo, do: Samen.Repo.compiled!(#{inspect(key)})
      end
      """)

    module.repo()
  end

  describe "at compile time" do
    test "an app without a repo key fails to compile, and the error says what to write" do
      error = assert_raise ArgumentError, fn -> compile(:samen_ai_prompt_repo) end

      assert error.message =~ "config :samen_core, :repo, MyApp.Repo"
      assert error.message =~ "config/config.exs"
      assert error.message =~ "mix deps.compile samen_core --force"

      put(repo: AppRepo)
      assert compile(:samen_ai_prompt_repo) == AppRepo
    end

    test "the key of the part wins over the one repo key" do
      put(repo: AppRepo, samen_replay_repo: OtherRepo)
      assert compile(:samen_replay_repo) == OtherRepo
      assert compile(:samen_ai_prompt_repo) == AppRepo
    end

    test "an app that sets only the keys it had before compiles, on its own repo" do
      for old <- [:reveal_grant_repo, :non_pii_repo, :verify_repo, :vault_repo] do
        put([{old, AppRepo}])
        assert compile(:samen_ai_prompt_repo) == AppRepo, "#{old} alone is not enough"
        Application.delete_env(:samen_core, old)
      end

      put(reveal_grant_repo: AppRepo, non_pii_repo: AppRepo, verify_repo: AppRepo, vault_repo: AppRepo)
      for key <- @part_keys, do: assert(compile(key) == AppRepo)
    end

    test "the one repo key wins over a key that belongs to another part" do
      put(repo: AppRepo, vault_repo: OtherRepo)
      assert compile(:samen_ai_prompt_repo) == AppRepo
    end
  end

  describe "at run time" do
    @readers [
      {:reveal_grant_repo, &Samen.Reveal.Grants.repo/0},
      {:non_pii_repo, &Samen.NonPii.repo/0},
      {:audit_chain_repo, &Samen.AuditChain.repo/0},
      {:impersonation_repo, &Samen.Impersonation.Sessions.repo/0},
      {:operator_suspension_repo, &Samen.OperatorPlane.Suspension.repo/0},
      {:break_glass_anchor_repo, &Samen.BreakGlass.Reconciliation.repo/0},
      {:query_budget_ledger_repo, &Samen.Aggregate.QueryBudget.repo/0}
    ]

    test "each reader uses the one repo key, and its own key wins over it" do
      for {key, reader} <- @readers do
        assert_raise RuntimeError, ~r/config :samen_core, :repo, MyApp\.Repo/, reader

        put(repo: AppRepo)
        assert reader.() == AppRepo, "#{key}: the one repo key is not read"

        put([{key, OtherRepo}])
        assert reader.() == OtherRepo, "#{key}: its own key does not win"

        for k <- [:repo, key], do: Application.delete_env(:samen_core, k)
      end
    end

    test "configured/1 answers the first key set, then the one repo key, then nil" do
      assert Samen.Repo.configured([:webhook_repo, :verify_repo]) == nil
      put(repo: AppRepo)
      assert Samen.Repo.configured([:webhook_repo, :verify_repo]) == AppRepo
      put(verify_repo: OtherRepo)
      assert Samen.Repo.configured([:webhook_repo, :verify_repo]) == OtherRepo
    end

    test "the one repo key switches on nothing that is off until its own key is set" do
      put(repo: AppRepo)
      refute Samen.AI.Trace.store_configured?()
      put(samen_ai_model_call_repo: AppRepo)
      assert Samen.AI.Trace.store_configured?()
    end
  end

  describe "mix samen.doctor" do
    defp repo_row, do: Enum.find(Doctor.report(), &(&1.plane == "repo"))

    test "names a key that points at another repo than the one repo key" do
      assert repo_row().status =~ "not configured"

      put(repo: AppRepo, vault_repo: AppRepo)
      assert %{adapter: adapter, status: "ready"} = repo_row()
      assert adapter == inspect(AppRepo)

      put(verify_repo: OtherRepo)
      assert repo_row().status == "ready; other keys name another repo: :verify_repo (#{inspect(OtherRepo)})"
    end
  end

  test "no source file of the framework names its test repo as the repo of a resource" do
    files = Path.wildcard(Path.expand("../lib/**/*.ex", __DIR__))
    assert length(files) > 500

    for file <- files, source = File.read!(file) do
      refute source =~ ~r/compile_env[^\n]*SamenCore\.TestRepo/, "#{file} falls back to the framework's test repo"
    end
  end
end
