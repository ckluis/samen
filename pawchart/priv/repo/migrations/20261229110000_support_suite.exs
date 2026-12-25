defmodule PawChart.Repo.Migrations.SupportSuite do
  @moduledoc """
  Support belongs to the framework (ADR-058): version 5 of the framework's schema takes over the tables of `PawChart.Support`, moves the desk of
  `PawChart.Operator` into them, and drops the operator's tables. `down` makes them again, with every row the operator has by then.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 5, otp_app: :pawchart, repo: PawChart.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 4, otp_app: :pawchart, repo: PawChart.Repo)
end
