defmodule Samen.WebTest.Repo.Migrations.SamenAiEvalDataset do
  @moduledoc """
  The datasets evals run on (`ai_eval_dataset`). The DDL, the indexes and the catalog rows live once in
  `Samen.AI.EvalDataset.Migration`; every host that mounts `Samen.AI.Domain` delegates to it.
  """
  use Samen.Migration

  def up, do: Samen.AI.EvalDataset.Migration.up(__MODULE__)
  def down, do: Samen.AI.EvalDataset.Migration.down()
end
