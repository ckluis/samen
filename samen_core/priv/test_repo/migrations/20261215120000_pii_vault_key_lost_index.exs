defmodule SamenCore.TestRepo.Migrations.PiiVaultKeyLostIndex do
  @moduledoc """
  A partial index on the subjects whose vault rows are recorded `key_lost` (`Samen.Vault.recorded_lost_count/2` reads it
  without scanning the table).
  """
  use Ecto.Migration

  def up do
    create_if_not_exists(index(:pii_vault, [:subject_id], where: "state = 'key_lost'", name: :pii_vault_key_lost_index))
  end

  def down, do: drop_if_exists(index(:pii_vault, [:subject_id], name: :pii_vault_key_lost_index))
end
