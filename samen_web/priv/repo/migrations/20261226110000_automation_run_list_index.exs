defmodule Samen.WebTest.Repo.Migrations.AutomationRunListIndex do
  @moduledoc "The index of the list of runs (ADR-061 §6): `war_run` by organisation, newest first."
  use Samen.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @resources [Samen.WebTest.Automation.Run]

  def up, do: create_org_keyset_indexes(@resources, concurrently: true)
  def down, do: drop_org_keyset_indexes(@resources, concurrently: true)
end
