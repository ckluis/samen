defmodule Driftwood.Repo.Migrations.WorkflowSuites do
  @moduledoc """
  Automation and Chat belong to the framework (ADR-058): version 8 of the framework's schema takes over their tables. The rows and
  the names stay; lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 8, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 7, otp_app: :driftwood, repo: Driftwood.Repo)
end
