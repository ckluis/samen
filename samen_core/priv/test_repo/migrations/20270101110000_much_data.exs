defmodule SamenCore.TestRepo.Migrations.MuchData do
  @moduledoc "Version 10 of the framework's schema (ADR-055): `BIGINT` for the money of the revenue rollup; this app lists no suite the step adds indexes to."
  use Ecto.Migration
  def up, do: Samen.Schema.up(__MODULE__, version: 10, otp_app: :samen_core, repo: SamenCore.TestRepo)
  def down, do: Samen.Schema.down(__MODULE__, version: 9, otp_app: :samen_core, repo: SamenCore.TestRepo)
end
