defmodule SamenCore.TestRepo.Migrations.TimeZones do
  @moduledoc """
  Version 14 of the framework's schema (ADR-055): the time zone of a person, an organization and a workflow's schedule. The fixture mounts
  Automation itself, so its workflow gets the column from the framework's helper.
  """
  use Samen.Migration

  alias Samen.Automation.Migration
  alias SamenCore.Support.AutomationFixture.Workflow

  def up do
    Samen.Schema.up(__MODULE__, version: 14, otp_app: :samen_core, repo: SamenCore.TestRepo)
    Migration.add_schedule_time_zone(__MODULE__, Workflow)
  end

  def down do
    Migration.remove_schedule_time_zone(Workflow)
    Samen.Schema.down(__MODULE__, version: 13, otp_app: :samen_core, repo: SamenCore.TestRepo)
  end
end
