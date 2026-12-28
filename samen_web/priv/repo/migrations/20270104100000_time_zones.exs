defmodule Samen.WebTest.Repo.Migrations.TimeZones do
  @moduledoc """
  Version 14 of the framework's schema (`Samen.Schema.V14`): the time zone of a person, an organization and a workflow's schedule. No row changes. The
  test host mounts its own Automation, so its workflow gets the column from the framework's helper.
  """
  use Samen.Migration

  alias Samen.Automation.Migration
  alias Samen.WebTest.Automation.Workflow

  def up do
    Samen.Schema.up(__MODULE__, version: 14, otp_app: :samen_web, repo: Samen.WebTest.Repo)
    Migration.add_schedule_time_zone(__MODULE__, Workflow)
  end

  def down do
    Migration.remove_schedule_time_zone(Workflow)
    Samen.Schema.down(__MODULE__, version: 13, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  end
end
