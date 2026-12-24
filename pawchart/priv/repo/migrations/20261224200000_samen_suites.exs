defmodule PawChart.Repo.Migrations.SamenSuites do
  @moduledoc """
  Version 2 of the framework's schema (ADR-058): the tables of Primitives belong to the framework's suites. The rows and the
  names stay; lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 2, otp_app: :pawchart, repo: PawChart.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 1, otp_app: :pawchart, repo: PawChart.Repo)
end
