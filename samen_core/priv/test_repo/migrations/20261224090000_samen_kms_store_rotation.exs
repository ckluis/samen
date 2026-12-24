defmodule SamenCore.TestRepo.Migrations.SamenKmsStoreRotation do
  @moduledoc "Step 2 of the managed key store's tables (ADR-057 §7): what a rotation of the master key records."
  use Ecto.Migration

  def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 2)
  def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 1)
end
