defmodule Demo.Repo.Migrations.WorkflowSuites do
  @moduledoc """
  Cms belongs to the framework (ADR-058): version 8 of the framework's schema takes over its tables. The rows and
  the names stay; lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 8, otp_app: :demo, repo: Demo.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 7, otp_app: :demo, repo: Demo.Repo)
end
