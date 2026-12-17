defmodule SamenCore.TestRepo.Migrations.KmsStoreBinding do
  @moduledoc """
  The one row that binds this database to its key store (`Samen.Kms.Binding`).
  """
  use Ecto.Migration

  def up do
    create table(:kms_store_binding, primary_key: false) do
      add(:id, :integer, null: false, primary_key: true)
      add(:store_id, :string, null: false)
      add(:bound_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:kms_store_binding, :kms_store_binding_one_row, check: "id = 1"))
  end

  def down, do: drop_if_exists(table(:kms_store_binding))
end
