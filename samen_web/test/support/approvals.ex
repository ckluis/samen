defmodule Samen.WebTest.Approvals do
  @moduledoc """
  The approvals engine of the samen_web test host, on the framework's `Samen.Scopes.Approvals`. The host stays UNWIRED by default (other
  suites prove what a page says then); a test that needs the engine calls `wire!/0` from its `setup`, which restores the previous
  wiring on exit.
  """

  @doc "Wire the engine and the `pii_reveal` + `ai_agent_write` kinds (plus `kinds`) for the running test."
  def wire!(kinds \\ %{}) do
    put(Samen.Approvals, approval_resource: Samen.Scopes.Approvals.Approval, repo: Samen.WebTest.Repo)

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
