defmodule SamenCore.TestRepo.Migrations.FingerprintsToFindBy do
  @moduledoc "Version 13 of the framework's schema (ADR-055): the fingerprints a contact and a billing customer are found by (`Samen.Pii.Lookup`)."
  use Ecto.Migration
  def up, do: Samen.Schema.up(__MODULE__, version: 13, otp_app: :samen_core, repo: SamenCore.TestRepo)
  def down, do: Samen.Schema.down(__MODULE__, version: 10, otp_app: :samen_core, repo: SamenCore.TestRepo)
end
