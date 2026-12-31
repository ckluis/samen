defmodule Samen.RowSecurityWorkersTest do
  @moduledoc """
  Whose rows each background worker of the framework works on (ADR-066). A job starts with the organization in its arguments
  (`"org_id"`), and with none when it has none: a worker nobody thought about would find no rows in an app with the second
  lock on, and say that there was nothing to do. So each worker names its rows itself, or is in one of the two lists.
  """
  use ExUnit.Case, async: true

  # the job is made with the organization in its arguments
  @org_in_args ~w(
    Samen.Automation.AskWorker Samen.Automation.DispatchWorker Samen.Automation.EmailWorker Samen.Automation.EventWorker
    Samen.Automation.StepWorker Samen.Delivery.Lifecycle.EmailWorker Samen.Delivery.StoppedAddress.Worker
    Samen.Erasure.RequestWorker Samen.Marketing.CampaignWorker Samen.Notifications.EmailDispatchWorker
    Samen.Scopes.Marketing.SendWorker Samen.Webhook.DeliveryWorker
  )

  # they read and write the audit trail, the key store and the lists of the database itself, which the lock does not cover
  @no_covered_table ~w(
    Samen.Anchor.SealWorker Samen.AuditChain.VerifyWorker Samen.AuditEvent.PartitionManager Samen.Backup.VerificationWorker
    Samen.BreakGlass.ReconcileWorker Samen.Kms.ErasureList.ExportWorker
  )

  defp workers do
    for path <- Path.wildcard("lib/**/*.ex"), source = File.read!(path), [before, _] <- [Regex.split(~r/^  use Oban\.Worker/m, source, parts: 2)], into: %{} do
      [module] = ~r/^defmodule (\S+) do/m |> Regex.scan(before, capture: :all_but_first) |> List.last()
      {module, source}
    end
  end

  test "each worker names its rows, has an organization in its arguments, or reads no covered table" do
    workers = workers()
    assert map_size(workers) > 25

    named = for {module, source} <- workers, source =~ "RowSecurity.", do: module
    listed = @org_in_args ++ @no_covered_table

    assert Enum.sort(Map.keys(workers) -- (named ++ listed)) == []
    # a list says nothing about a worker that is gone, or that names its rows by now
    assert listed -- Map.keys(workers) == []
    assert listed -- (listed -- named) == []
  end
end
