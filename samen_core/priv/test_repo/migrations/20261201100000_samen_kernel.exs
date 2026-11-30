defmodule SamenCore.TestRepo.Migrations.SamenKernel do
  @moduledoc """
  The framework's kernel schema (ADR-055) for the samen_core test host: one delegate migration, the same door every
  other host and every generated app goes through. This host carries copied migrations for most kernel tables, which the
  delegate adopts (its `aqb_query_ledger` is an Ecto-DSL variant the delegate converges); it creates the ones this
  host never had.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: SamenCore.TestRepo)
  def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: SamenCore.TestRepo)
end
