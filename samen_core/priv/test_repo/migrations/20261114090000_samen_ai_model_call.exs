defmodule SamenCore.TestRepo.Migrations.SamenAiModelCall do
  @moduledoc """
  The model-call trace table (`ai_model_call`). The DDL, the tenant keyset index and the catalog rows live once
  in `Samen.AI.ModelCall.Migration`; every host that mounts `Samen.AI.Domain` delegates to it.
  """
  use Samen.Migration

  def up, do: Samen.AI.ModelCall.Migration.up(__MODULE__)
  def down, do: Samen.AI.ModelCall.Migration.down()
end
