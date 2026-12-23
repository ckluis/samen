defmodule Samen.AI.AgentInstallTest do
  @moduledoc """
  What an agent needs to run (`Samen.AI.Install`), and what a start answers when it is not there. Each missing item is
  taken away from the test host, whose own complete installation is the control.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.AI.Agent.Breaker
  alias Samen.AI.Install
  alias SamenCore.TestRepo

  @org "0f000000-0000-4000-8000-0000000000d1"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)
    Samen.TestSandbox.shared!(TestRepo)
    :ok
  end

  defp host(overrides \\ []) do
    Map.merge(%{ash_domains: [Samen.AI.Domain], host_domains: [Samen.AI.Domain], repos: [TestRepo]}, Map.new(overrides))
  end

  test "the seven resources of the domain are the ones checked" do
    assert Enum.sort(Ash.Domain.Info.resources(Samen.AI.Domain)) == Enum.sort(Enum.map(Install.repo_keys(), &elem(&1, 0)))
    assert length(Install.tables()) == 7
  end

  test "an app's agents are its own modules that use Samen.AI.Agent" do
    assert Install.agents(:ash) == []

    [{module, _}] =
      Code.compile_string("""
      defmodule Samen.AI.AgentInstallTest.Sample do
        use Samen.AI.Agent, name: "install_sample", goal_prompt: "Reply FINAL: ok."
      end
      """)

    :ok = :application.load({:application, :samen_install_sample, [modules: [module, Samen.AI.Install]]})
    on_exit(fn -> :application.unload(:samen_install_sample) end)
    assert Install.agents(:samen_install_sample) == [module]
  end

  test "a complete installation has no problems" do
    assert Install.problems(host()) == []
  end

  test "a domain missing from either list is named with that list" do
    assert [problem] = Install.problems(host(ash_domains: []))
    assert problem =~ "Samen.AI.Domain is not in the app's own `ash_domains`"

    assert [problem] = Install.problems(host(host_domains: []))
    assert problem =~ "Samen.AI.Domain is not in `config :samen_core, :host_domains`"
  end

  test "a repo key left at its default is named with the line to add" do
    repo_of = fn resource -> if resource == Samen.AI.Agent.Kill, do: Some.FrameworkRepo, else: TestRepo end
    assert [problem] = Install.problems(host(repo_of: repo_of, configured: fn _ -> nil end))
    assert problem =~ "`config :samen_core, :samen_ai_agent_kill_repo, SamenCore.TestRepo`"
  end

  test "a repo key set after samen_core was compiled asks for a recompile, not for the line" do
    repo_of = fn resource -> if resource == Samen.AI.Agent.Run, do: Some.FrameworkRepo, else: TestRepo end
    assert [problem] = Install.problems(host(repo_of: repo_of, configured: fn _ -> TestRepo end))
    assert problem =~ "mix deps.compile samen_core --force"
    refute problem =~ "add `config"
  end

  test "a missing table is named" do
    for table <- Install.tables() do
      TestRepo.query!("ALTER TABLE #{table} RENAME TO #{table}_away")
      assert [problem] = Install.problems(host())
      assert problem =~ "table #{table} "
      TestRepo.query!("ALTER TABLE #{table}_away RENAME TO #{table}")
    end

    assert Install.problems(host()) == []
  end

  test "a missing column is named" do
    TestRepo.query!("ALTER TABLE ai_agent_run DROP COLUMN arn_hooks")
    assert [problem] = Install.problems(host())
    assert problem =~ "column ai_agent_run.arn_hooks "
  end

  describe "what a start answers" do
    test "an installed agent may start" do
      assert Breaker.check_start(@org, "install_probe") == :ok
    end

    test "a table that does not exist answers :not_installed" do
      TestRepo.query!("ALTER TABLE ai_agent_kill RENAME TO ai_agent_kill_away")
      capture_log(fn -> assert Breaker.check_start(@org, "install_probe") == {:error, :not_installed} end)
      # Only the reason is new: the kill check itself still answers "stopped".
      capture_log(fn -> assert Breaker.definition_killed?(@org, "install_probe") end)
    end

    test "a table that exists and cannot be read stays :killed" do
      TestRepo.query!("ALTER TABLE ai_agent_kill RENAME COLUMN akl_killed_at TO akl_elsewhere")
      capture_log(fn -> assert Breaker.check_start(@org, "install_probe") == {:error, :killed} end)
      # The kill check itself is as closed as before.
      capture_log(fn -> assert Breaker.definition_killed?(@org, "install_probe") end)
    end

    test "the operator's host switch is :killed whatever the tables are" do
      TestRepo.query!("ALTER TABLE ai_agent_kill RENAME TO ai_agent_kill_away")
      previous = Application.get_env(:samen_core, Samen.AI.Agent)
      Application.put_env(:samen_core, Samen.AI.Agent, Keyword.put(previous || [], :kill_switch, true))

      on_exit(fn ->
        if previous, do: Application.put_env(:samen_core, Samen.AI.Agent, previous), else: Application.delete_env(:samen_core, Samen.AI.Agent)
      end)

      assert Breaker.check_start(@org, "install_probe") == {:error, :killed}
    end
  end
end
