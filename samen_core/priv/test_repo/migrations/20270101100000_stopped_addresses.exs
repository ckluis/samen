defmodule SamenCore.TestRepo.Migrations.StoppedAddresses do
  @moduledoc "Version 9 of the framework's schema (ADR-055): the list of stopped addresses (`Samen.Delivery.StoppedAddress`)."
  use Ecto.Migration
  def up, do: Samen.Schema.up(__MODULE__, version: 9, otp_app: :samen_core, repo: SamenCore.TestRepo)
  def down, do: Samen.Schema.down(__MODULE__, version: 1, otp_app: :samen_core, repo: SamenCore.TestRepo)
end
