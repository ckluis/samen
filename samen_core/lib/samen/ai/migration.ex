defmodule Samen.AI.Migration do
  @moduledoc """
  The DDL for every table of `Samen.AI.Domain`, with its indexes and its catalog rows, held once so a host that
  adopts the AI plane adds one two-line delegate:

      defmodule MyApp.Repo.Migrations.SamenAi do
        use Samen.Migration

        def up, do: Samen.AI.Migration.up(__MODULE__)
        def down, do: Samen.AI.Migration.down()
      end

  `mix samen.gen.agent` writes this migration with the first agent of an app. It creates `ai_prompt`,
  `ai_support_reply_draft`, `ai_agent_run`, `ai_agent_turn`, `ai_agent_kill`, `ai_agent_fold_source`,
  `ai_model_call` and `ai_eval_dataset` (the last two through `Samen.AI.ModelCall.Migration` and `Samen.AI.EvalDataset.Migration`).

  A host whose own migrations already create these tables keeps them and does not add the delegate: `up/1` creates
  tables and fails on one that exists. `mix samen.verify.agent_install` names what such a host is missing.
  """

  import Ecto.Migration

  alias Samen.AI.Agent.FoldSource
  alias Samen.AI.Agent.Kill
  alias Samen.AI.Agent.Run
  alias Samen.AI.Agent.Turn
  alias Samen.AI.Prompt
  alias Samen.AI.SupportReplyDraft

  # `ai_model_call` and `ai_eval_dataset` have their own migration modules, which lay their catalog rows and keyset indexes.
  @resources [Prompt, SupportReplyDraft, Run, Turn, Kill, FoldSource]

  @doc "Create the tables, their indexes and their catalog rows. `caller` is the migration module."
  @spec up(module()) :: :ok
  def up(caller) do
    prompt()
    support_reply_draft()
    agent_run()
    agent_turn()
    agent_kill()
    agent_fold_source()

    # ARCH-4: the tenant keyset index (org_id, <keyset sort>, id) of each table.
    Samen.Migration.__org_keyset_indexes__(:up, caller, @resources, [])
    Samen.Migration.__catalog_sync__(caller, @resources, [])
    Samen.AI.ModelCall.Migration.up(caller)
    Samen.AI.EvalDataset.Migration.up(caller)
  end

  @doc "Drop the tables and their catalog rows."
  @spec down() :: :ok
  def down do
    Samen.AI.EvalDataset.Migration.down()
    Samen.AI.ModelCall.Migration.down()
    Samen.Migration.__catalog_sync_down__(@resources, [])

    for resource <- Enum.reverse(@resources), do: drop(table(AshPostgres.DataLayer.Info.table(resource)))
    :ok
  end

  defp prompt do
    create table(:ai_prompt, primary_key: false) do
      add(:aip_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:aip_org_id, :uuid, null: false)
      add(:aip_name, :text, null: false)
      add(:aip_version, :bigint, null: false)
      add(:aip_body, :text, null: false)
      add(:aip_inserted_at, :utc_datetime, null: false)
      add(:aip_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:ai_prompt, [:aip_org_id, :aip_name, :aip_version], name: "ai_prompt_name_version_index"))
  end

  defp support_reply_draft do
    create table(:ai_support_reply_draft, primary_key: false) do
      add(:sas_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:sas_org_id, :uuid, null: false)
      add(:sas_to_subscriber_id, :uuid, null: false)
      add(:sas_inbound_ref, :text)
      add(:sas_subject, :text)
      add(:sas_body, :text, null: false)
      add(:sas_requested_by, :text)
      add(:sas_status, :text, null: false, default: "draft")
      add(:sas_simulated, :boolean, null: false, default: false)
      add(:sas_inserted_at, :utc_datetime, null: false)
      add(:sas_updated_at, :utc_datetime, null: false)
    end

    create(index(:ai_support_reply_draft, [:sas_org_id], name: "ai_support_reply_draft_org_idx"))
  end

  defp agent_run do
    create table(:ai_agent_run, primary_key: false) do
      add(:arn_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:arn_org_id, :uuid, null: false)
      add(:arn_agent, :text, null: false)
      add(:arn_agent_module, :text)
      add(:arn_owner_id, :text)
      # AshStateMachine state, stored as text.
      add(:arn_state, :text, null: false, default: "queued")
      add(:arn_current_turn, :bigint, null: false, default: 0)
      add(:arn_next_turn_at, :utc_datetime_usec)
      add(:arn_started_at, :utc_datetime_usec)
      add(:arn_cancel_requested_at, :utc_datetime_usec)
      add(:arn_error_kind, :text)
      add(:arn_max_turns, :bigint, null: false)
      add(:arn_max_tool_calls, :bigint, null: false)
      add(:arn_max_input_tokens, :bigint, null: false)
      add(:arn_max_output_tokens, :bigint, null: false)
      add(:arn_max_cached_input_tokens, :bigint, null: false, default: 600_000)
      add(:arn_context_cutoff_tokens, :bigint, null: false, default: 42_000)
      add(:arn_deadline_seconds, :bigint, null: false)
      add(:arn_tool_calls_used, :bigint, null: false, default: 0)
      add(:arn_input_tokens_used, :bigint, null: false, default: 0)
      add(:arn_cached_input_tokens_used, :bigint, null: false, default: 0)
      add(:arn_output_tokens_used, :bigint, null: false, default: 0)
      add(:arn_origin, :text)
      add(:arn_depth, :bigint, null: false, default: 0)
      add(:arn_chain, {:array, :text}, null: false, default: [])
      add(:arn_hooks, {:array, :text}, null: false, default: [])
      # Vault-routed: only ever a token at rest.
      add(:pii_arn_transcript, :text)
      add(:arn_inserted_at, :utc_datetime, null: false)
      add(:arn_updated_at, :utc_datetime, null: false)
    end

    create(index(:ai_agent_run, [:arn_org_id], name: "ai_agent_run_org_idx"))
    # The due scan's selector (`next_turn_at <= now`).
    create(index(:ai_agent_run, [:arn_next_turn_at], name: "ai_agent_run_next_turn_at_idx"))
  end

  defp agent_turn do
    create table(:ai_agent_turn, primary_key: false) do
      add(:atn_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:atn_org_id, :uuid, null: false)
      add(:atn_run_id, :uuid, null: false)
      add(:atn_turn_index, :bigint, null: false)
      add(:atn_status, :text, null: false)
      add(:atn_tool_kind, :text)
      add(:atn_arg_keys, {:array, :text}, null: false, default: [])
      add(:atn_error_kind, :text)
      add(:atn_input_tokens, :bigint, null: false, default: 0)
      add(:atn_cached_input_tokens, :bigint, null: false, default: 0)
      add(:atn_output_tokens, :bigint, null: false, default: 0)
      add(:atn_duration_ms, :bigint, null: false, default: 0)
      add(:atn_provider, :text)
      add(:atn_simulated, :boolean, null: false, default: false)
      add(:atn_meta, :map, null: false, default: %{})
      add(:atn_inserted_at, :utc_datetime, null: false)
      add(:atn_updated_at, :utc_datetime, null: false)
    end

    # The crash-replay idempotency key.
    create(unique_index(:ai_agent_turn, [:atn_run_id, :atn_turn_index], name: "ai_agent_turn_run_turn_index"))
    create(index(:ai_agent_turn, [:atn_org_id], name: "ai_agent_turn_org_idx"))
  end

  defp agent_kill do
    create table(:ai_agent_kill, primary_key: false) do
      add(:akl_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:akl_org_id, :uuid, null: false)
      add(:akl_agent, :text, null: false)
      add(:akl_reason, :text, null: false)
      add(:akl_killed_at, :utc_datetime_usec, null: false)
      add(:akl_killed_by, :text)
      add(:akl_rearmed_at, :utc_datetime_usec)
      add(:akl_rearmed_by, :text)
      add(:akl_inserted_at, :utc_datetime, null: false)
      add(:akl_updated_at, :utc_datetime, null: false)
    end

    # The upsert identity that makes a repeated trip idempotent.
    create(unique_index(:ai_agent_kill, [:akl_org_id, :akl_agent], name: "ai_agent_kill_org_agent_index"))
  end

  defp agent_fold_source do
    create table(:ai_agent_fold_source, primary_key: false) do
      add(:afs_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:afs_org_id, :uuid, null: false)
      add(:afs_run_id, :uuid, null: false)
      add(:afs_fold_n, :bigint, null: false)
      # A pseudonym under the subject's key, never a subject id.
      add(:afs_subject_ref, :text, null: false)
      add(:afs_withdrawn_at, :utc_datetime_usec)
      add(:afs_inserted_at, :utc_datetime, null: false)
      add(:afs_updated_at, :utc_datetime, null: false)
    end

    create(
      unique_index(:ai_agent_fold_source, [:afs_run_id, :afs_fold_n, :afs_subject_ref],
        name: "ai_agent_fold_source_run_fold_ref_index"
      )
    )

    # The withdrawal walk's match: every citing fold from a pseudonym alone.
    create(index(:ai_agent_fold_source, [:afs_subject_ref], name: "ai_agent_fold_source_ref_idx"))
    create(index(:ai_agent_fold_source, [:afs_org_id], name: "ai_agent_fold_source_org_idx"))
  end
end
