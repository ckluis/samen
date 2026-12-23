require Samen.Approvals.Blueprint

Samen.Approvals.Blueprint.define_approval(
  Samen.WebTest.Approvals.Approval,
  :samen_web,
  Samen.WebTest.Approvals,
  Samen.WebTest.Repo,
  "wav"
)

defmodule Samen.WebTest.Approvals do
  @moduledoc """
  The approvals engine of the samen_web test host, materialized the way a generated app does it
  (`Samen.Approvals.Blueprint.define_approval/5`). The host stays UNWIRED by default (other suites prove what a page says
  then); a test that needs the engine calls `wire!/0` from its `setup`, which restores the previous wiring on exit.
  Fresh `wav` abbrev (`mix samen.abbrev.reserve --host samen_web --abbrev wav --owner Samen.WebTest.Approvals.Approval`).
  """
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(Samen.WebTest.Approvals.Approval)
  end

  @doc "Wire the engine and the `pii_reveal` + `ai_agent_write` kinds (plus `kinds`) for the running test."
  def wire!(kinds \\ %{}) do
    put(Samen.Approvals, approval_resource: Samen.WebTest.Approvals.Approval, repo: Samen.WebTest.Repo)

    put(Samen.Approvals.Registry,
      kinds:
        Map.merge(
          %{
            "pii_reveal" => {:operator, Samen.Reveal.ApprovalHandler},
            "ai_agent_write" => {:tenant, Samen.AI.Agent.WriteProposal}
          },
          kinds
        )
    )
  end

  defp put(key, value) do
    prev = Application.get_env(:samen_core, key)
    Application.put_env(:samen_core, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      if prev, do: Application.put_env(:samen_core, key, prev), else: Application.delete_env(:samen_core, key)
    end)
  end
end
