defmodule Samen.Schema.Step do
  @moduledoc """
  One frozen version of a `Samen.Schema.Component` (ADR-055). A released step is NEVER edited: a change to the
  schema is a new step. `up/1` and `down/1` queue `Ecto.Migration` commands (they run inside the delegate
  migration's DDL transaction, in the same transaction as the version stamp); `meta/0` says what kind of step it is. `up/1` may return `{:ok, notes}`: the adoption report, which
  `Samen.Schema.Component.up/3` logs and returns.

    * `phase` - `:expand` (additive, must be reversible), `:contract` or `:data` (declare `reversible: false`;
      their `down/1` is never called, the component raises `Samen.Schema.Irreversible` naming the step)
    * `reversible` - whether `down/1` is a real inverse
    * `notes` - what an operator must know before applying it
  """

  @type meta :: %{
          required(:phase) => :expand | :contract | :data,
          required(:reversible) => boolean(),
          optional(:notes) => [String.t()]
        }

  @callback tables() :: [String.t()]
  @callback up(Samen.Schema.Ctx.t()) :: :ok | {:ok, notes :: [String.t()]}
  @callback down(Samen.Schema.Ctx.t()) :: :ok
  @callback meta() :: meta()
end
