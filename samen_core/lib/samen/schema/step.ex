defmodule Samen.Schema.Step do
  @moduledoc false
  # One frozen version of a `Samen.Schema.Component` (ADR-055). A released step is NEVER edited: a change to the
  # schema is a new step. `up/1` and `down/1` queue `Ecto.Migration` commands (they run inside the delegate
  # migration's DDL transaction, in the same transaction as the version stamp); `meta/0` says what kind of step it is. `up/1` may return `{:ok, notes}`: the adoption report, which
  # `Samen.Schema.Component.up/3` logs and returns.
  #
  #   * `phase` - `:expand` (additive, must be reversible), `:contract` or `:data` (declare `reversible: false`;
  #     their `down/1` is never called, the component raises `Samen.Schema.Irreversible` naming the step)
  #   * `reversible` - whether `down/1` is a real inverse
  #   * `notes` - what an operator must know before applying it

  @type meta :: %{
          required(:phase) => :expand | :contract | :data,
          required(:reversible) => boolean(),
          optional(:notes) => [String.t()]
        }

  @callback tables() :: [String.t()]
  @callback up(Samen.Schema.Ctx.t()) :: :ok | {:ok, notes :: [String.t()]}
  @callback down(Samen.Schema.Ctx.t()) :: :ok
  @callback meta() :: meta()

  # Of a step that only some apps need (`Samen.Schema.V02`):

  @doc "Whether this app needs the step. A step without this callback is needed by every app."
  @callback needed?() :: boolean()

  @doc "The groups (`{group, tables}`) the step still has to move in `repo`, also when the database is at its version."
  @callback pending_groups(repo :: module(), component :: String.t()) :: [{atom(), [String.t()]}]

  @doc "What the step would do with a group, for the dry run."
  @callback plan(Samen.Schema.Ctx.t(), group :: atom()) :: Samen.Schema.Adopt.plan() | contract()

  @typedoc "What a step that removes something would do with a group: the changes, or the work that has to be finished first."
  @type contract :: {:contract, [String.t()]} | {:open_work, [String.t()]}

  @doc "The columns of a group that a later step removes, by role, as `{table, column}`. A database that lacks one has the group's shape too."
  @callback removed_later(group :: atom()) :: [{String.t(), String.t()}]

  @optional_callbacks needed?: 0, pending_groups: 2, plan: 2, removed_later: 1
end
