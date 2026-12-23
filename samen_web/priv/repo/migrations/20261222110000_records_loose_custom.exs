defmodule Samen.WebTest.Repo.Migrations.RecordsLooseCustom do
  @moduledoc "The custom bag of `Samen.WebTest.Records.Loose` (`wrl_custom`), for the operator record drill-in's filter proof."
  use Samen.Migration

  def up do
    alter table(:wrl_item) do
      add(:wrl_custom, :map, default: %{})
    end

    catalog_sync([Samen.WebTest.Records.Loose])
  end

  def down do
    alter table(:wrl_item) do
      remove(:wrl_custom)
    end
  end
end
