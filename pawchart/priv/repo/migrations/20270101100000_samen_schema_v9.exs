defmodule PawChart.Repo.Migrations.SamenSchemaV9 do
  @moduledoc """
  Version 9 of the framework's schema (ADR-055): the list of the addresses an organization writes to no more
  (`Samen.Delivery.StoppedAddress`).
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 9, otp_app: :pawchart, repo: PawChart.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 7, otp_app: :pawchart, repo: PawChart.Repo)
end
