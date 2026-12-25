defmodule Samen.Transformers.VersionMeaning do
  @moduledoc false
  # Describes a generated `<Resource>.Version` table: the table, its fields and its link to the record.
  #
  # `ash_paper_trail` generates the resource, so no author has a place to write these texts. A text that is already there is kept.
  # A resource is a history table when it has the three attributes the generator always declares.
  use Spark.Dsl.Transformer

  alias Ash.Resource.Info
  alias Spark.Dsl.Transformer

  @marks [:version_source_id, :version_action_type, :changes]

  @table "The history of one record: one row for each create, update, archive and delete, written in the same transaction as the change. " <>
           "Reads are limited to the actor's own organization."

  @fields %{
    id: "Identifier of the row in the history, not of the record it is about.",
    version_action_type: "What was done to the record; archiving counts as a destroy.",
    changes:
      "The fields of the record after the change, as a map: either the changed ones or all of them, as the resource chooses. " <>
        "A vault-routed field is kept as its vault reference, never as clear text.",
    version_source_id: "Id of the record that was changed.",
    version_inserted_at: "When the change was made, to the microsecond; the history is read in this order.",
    version_updated_at: "When this row of the history was last written, which is when it was made."
  }

  @source "The record whose history this is."

  @impl true
  def transform(dsl_state) do
    if Enum.all?(@marks, &Info.attribute(dsl_state, &1)), do: {:ok, describe(dsl_state)}, else: {:ok, dsl_state}
  end

  defp describe(dsl_state) do
    dsl_state
    |> describe_table()
    |> describe_entities([:attributes], @fields)
    |> describe_entities([:relationships], %{version_source: @source})
  end

  defp describe_table(dsl_state) do
    if blank?(Info.description(dsl_state)), do: Transformer.set_option(dsl_state, [:resource], :description, @table), else: dsl_state
  end

  defp describe_entities(dsl_state, path, texts) do
    for %{name: name, description: said} = entity <- Transformer.get_entities(dsl_state, path), blank?(said), text = texts[name], reduce: dsl_state do
      dsl_state -> Transformer.replace_entity(dsl_state, path, %{entity | description: text}, &(&1.name == name))
    end
  end

  defp blank?(text), do: text in [nil, ""]
end
