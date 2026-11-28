defmodule Samen.AI.ModelCall.Migration do
  @moduledoc """
  The DDL for `Samen.AI.ModelCall` (`ai_model_call`), its tenant keyset index and its catalog rows,
  held once so every host migration is a two-line delegate:

      defmodule MyApp.Repo.Migrations.SamenAiModelCall do
        use Samen.Migration

        def up, do: Samen.AI.ModelCall.Migration.up(__MODULE__)
        def down, do: Samen.AI.ModelCall.Migration.down()
      end

  A host that mounts `Samen.AI.Domain` adds this migration and sets
  `config :samen_core, :samen_ai_model_call_repo, MyApp.Repo`; without them it still gets the
  telemetry event and the OpenTelemetry span, and no row.
  """

  import Ecto.Migration

  @resources [Samen.AI.ModelCall]

  @doc "Create the table, its indexes and its catalog rows. `caller` is the migration module."
  @spec up(module()) :: :ok
  def up(caller) do
    create table(:ai_model_call, primary_key: false) do
      add(:sam_id, :uuid, null: false, primary_key: true)
      add(:sam_org_id, :uuid)
      add(:sam_kind, :text, null: false)
      add(:sam_agent, :text)
      add(:sam_provider, :text)
      add(:sam_model, :text)
      add(:sam_input_tokens, :bigint, null: false, default: 0)
      add(:sam_cached_input_tokens, :bigint, null: false, default: 0)
      add(:sam_output_tokens, :bigint, null: false, default: 0)
      add(:sam_latency_ms, :bigint, null: false)
      add(:sam_outcome, :text, null: false)
      add(:sam_error_kind, :text)
      add(:sam_simulated, :boolean, null: false)
      add(:sam_inserted_at, :utc_datetime, null: false)
      add(:sam_updated_at, :utc_datetime, null: false)
    end

    # The retention sweep's `inserted_at < cutoff` read.
    create(index(:ai_model_call, [:sam_inserted_at], name: "ai_model_call_inserted_idx"))

    # ARCH-4: the tenant keyset index (org_id, <keyset sort>, id).
    Samen.Migration.__org_keyset_indexes__(:up, caller, @resources, [])
    Samen.Migration.__catalog_sync__(caller, @resources, [])
    :ok
  end

  @doc "Drop the table and its catalog rows."
  @spec down() :: :ok
  def down do
    Samen.Migration.__catalog_sync_down__(@resources, [])
    Samen.Migration.__org_keyset_indexes__(:down, __MODULE__, @resources, [])
    drop(table(:ai_model_call))
    :ok
  end
end
