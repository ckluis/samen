defmodule PawChart.RepoKeyTest do
  @moduledoc """
  PawChart sets `config :samen_core, :repo` and none of the keys it replaces: the framework works from the one key.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  test "every framework resource is compiled for the repo of this app" do
    resources =
      for module <- Application.spec(:samen_core, :modules),
          Code.ensure_loaded?(module),
          function_exported?(module, :spark_is, 0),
          module.spark_is() == Ash.Resource,
          Ash.Resource.Info.data_layer(module) == AshPostgres.DataLayer,
          do: module

    # positive control: the walk finds the resources whose repo is a matter of config
    for module <- [Samen.CustomObjects.Record, Samen.AI.Prompt, Samen.AI.Agent.Run, Samen.Replay.Session], do: assert(module in resources)

    assert [] == for(module <- resources, repo = AshPostgres.DataLayer.Info.repo(module, :mutate), repo != PawChart.Repo, do: {module, repo})
  end

  test "the parts read the one repo key" do
    for key <- [:reveal_grant_repo, :non_pii_repo, :verify_repo, :tnt_record_repo, :impersonation_repo, :query_budget_ledger_repo] do
      assert Application.get_env(:samen_core, key) == nil, "#{key} is set: this host proves the one key"
    end

    for reader <- [
          &Samen.Reveal.Grants.repo/0,
          &Samen.NonPii.repo/0,
          &Samen.AuditChain.repo/0,
          &Samen.Impersonation.Sessions.repo/0,
          &Samen.OperatorPlane.Suspension.repo/0,
          &Samen.Aggregate.QueryBudget.repo/0
        ],
        do: assert(reader.() == PawChart.Repo)
  end

  test "the support drafts this app never adopted read as empty, not as a failure" do
    Samen.TestSandbox.shared!(PawChart.Repo)
    mount = Samen.Web.Mount.new(:ai, Samen.Scopes.Crm, PawChart.Repo, labels: %{})

    log = capture_log(fn -> assert {:ok, []} = Samen.Web.AI.Server.list_drafts_result(mount, Ash.UUID.generate()) end)
    refute log =~ "read failed"
  end
end
