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

defmodule Samen.Schema.OpenWork do
  @moduledoc """
  Raised by a step that removes what an earlier release runs, while the database still holds work for it (`Samen.Schema.V11`). `work` is the
  list of sentences that say what is open and what to do with it. Nothing was changed.
  """
  defexception [:message, :work]

  @impl true
  def exception(opts) do
    work = Keyword.fetch!(opts, :work)

    %__MODULE__{
      work: work,
      message:
        "Samen.Schema: this database holds work that only release 0.9.0 can finish (nothing was changed or stamped). Start 0.9.0 again, do the " <>
          "following there, then run the migration again (docs/upgrade/from-v0.9.0.md step D59):\n" <> Enum.map_join(work, "\n", &("  - " <> &1))
    }
  end
end

defmodule Samen.Schema.RollbackRefused do
  @moduledoc """
  Raised when rolling the kernel schema back would destroy rows without run-time consent (ADR-055 §5): a created group
  holds rows and `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` is not set in the environment of the process running the migration, or
  the audit chain holds history (never dropped; restore from a backup instead). Nothing was changed.
  """
  defexception [:message]

  @impl true
  def exception(opts), do: %__MODULE__{message: Keyword.fetch!(opts, :message)}
end

defmodule Samen.Schema.NotReady do
  @moduledoc """
  Raised when an app starts against a database that lacks the kernel schema this release needs
  (`Samen.Schema.Status.boot_check!/2`). The message names the component, the version the database has and the version the
  code needs, the command to run and the upgrade-guide step.
  """
  defexception [:message]
end
