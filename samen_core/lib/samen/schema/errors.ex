defmodule Samen.Schema.AdoptionError do
  @moduledoc """
  Raised when a table the framework schema would create already exists but does not match what the step defines
  (ADR-055 adoption rule). Nothing is changed and nothing is stamped: the migration's transaction rolls back.
  `differences` is the list `Samen.Schema.Diff.compare/2` returned (or the missing/present tables of a half-present
  group), `message` lists them.
  """
  defexception [:message, :differences]

  @impl true
  def exception(opts) do
    differences = Keyword.fetch!(opts, :differences)
    context = Keyword.fetch!(opts, :context)

    %__MODULE__{
      differences: differences,
      message:
        "Samen.Schema cannot adopt #{context}: it already exists and differs from the framework definition " <>
          "(nothing was changed or stamped). Differences:\n" <>
          Enum.map_join(differences, "\n", &("  - " <> Samen.Schema.Diff.format(&1)))
    }
  end
end

defmodule Samen.Schema.Irreversible do
  @moduledoc "Raised by `Samen.Schema.Component.down/3` for a step whose `meta/0` says `reversible: false` (point-in-time recovery is the control)."
  defexception [:message]

  @impl true
  def exception(opts) do
    %__MODULE__{
      message:
        "Samen.Schema step #{inspect(Keyword.fetch!(opts, :step))} (version #{Keyword.fetch!(opts, :version)}) is " <>
          "irreversible (#{Keyword.fetch!(opts, :phase)} phase); restore from a point-in-time backup instead of rolling it back"
    }
  end
end
