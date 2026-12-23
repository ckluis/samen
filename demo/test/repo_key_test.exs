defmodule Demo.RepoKeyTest do
  @moduledoc """
  Demo sets the repo keys of the parts and not `config :samen_core, :repo`: an app configured before that key existed compiles
  unchanged, on its own repo.
  """
  use ExUnit.Case, async: true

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

    assert [] == for(module <- resources, repo = AshPostgres.DataLayer.Info.repo(module, :mutate), repo != Demo.Repo, do: {module, repo})
  end

  test "demo does not set the one repo key" do
    assert Application.get_env(:samen_core, :repo) == nil
    assert Application.get_env(:samen_core, :reveal_grant_repo) == Demo.Repo
  end
end
