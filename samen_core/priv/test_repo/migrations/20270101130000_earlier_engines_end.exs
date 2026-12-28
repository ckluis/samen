defmodule SamenCore.TestRepo.Migrations.EarlierEnginesEnd do
  @moduledoc "What an app with its own mounts of Automation and Outreach runs in step D59: refuse open work of 0.9.0, and remove the columns only it reads."
  use Samen.Migration, phase: :contract

  def up do
    Samen.Sequences.Migration.finish_sequences(repo(), SamenCore.Support.OutreachFixture)
    Samen.Automation.Migration.finish_steps(repo(), SamenCore.Support.AutomationFixture)
  end
end
