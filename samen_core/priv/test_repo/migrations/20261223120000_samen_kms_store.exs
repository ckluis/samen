defmodule SamenCore.TestRepo.Migrations.SamenKmsStore do
  @moduledoc "The tables of the managed key store (ADR-057) in the samen_core test host: the delegate an app that chooses the store writes."
  use Ecto.Migration

  def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 1)
  def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 0)
end
