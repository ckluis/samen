defmodule Samen.AI.EvalDataset.Migration do
  @moduledoc """
  The DDL for `Samen.AI.EvalDataset` (`ai_eval_dataset`), its indexes and its catalog rows, held once. An app that already has the other
  tables of `Samen.AI.Domain` adds this delegate; `Samen.AI.Migration` creates the table for an app that has none yet:

      defmodule MyApp.Repo.Migrations.SamenAiEvalDataset do
        use Samen.Migration

        def up, do: Samen.AI.EvalDataset.Migration.up(__MODULE__)
        def down, do: Samen.AI.EvalDataset.Migration.down()
      end
  """

  import Ecto.Migration

  @resources [Samen.AI.EvalDataset]

  @doc "Create the table, its indexes and its catalog rows. `caller` is the migration module."
  @spec up(module()) :: :ok
  def up(caller) do
    create table(:ai_eval_dataset, primary_key: false) do
      add(:aed_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:aed_org_id, :uuid, null: false)
      add(:aed_name, :text, null: false)
      add(:aed_version, :bigint, null: false)
      add(:aed_feature, :text, null: false)
      add(:aed_bar, :float, null: false)
      add(:aed_cases, {:array, :map}, null: false)
      add(:aed_digest, :text, null: false)
      add(:aed_inserted_at, :utc_datetime, null: false)
      add(:aed_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:ai_eval_dataset, [:aed_org_id, :aed_name, :aed_version], name: "ai_eval_dataset_name_version_index"))

    Samen.Migration.__org_keyset_indexes__(:up, caller, @resources, [])
    Samen.Migration.__catalog_sync__(caller, @resources, [])
    :ok
  end

  @doc "Drop the table and its catalog rows."
  @spec down() :: :ok
  def down do
    Samen.Migration.__catalog_sync_down__(@resources, [])
    Samen.Migration.__org_keyset_indexes__(:down, __MODULE__, @resources, [])
    drop(table(:ai_eval_dataset))
    :ok
  end
end
