defmodule Samen.Suite.Reserved do
  @moduledoc """
  The abbrevs the framework's own suite resources use in a new app: `priv/samen/reserved_abbrevs.json`, a generated file
  (ADR-058). A framework resource may use its reserved abbrev although the registry names another owner for it, because an
  app has either the framework's resource or its own, never both under one abbrev.

  The file is written from the suites' declared defaults, never by hand:

      mix run --no-start -e "Samen.Suite.Reserved.write!()"

  A test compares it with the declarations, and requires each abbrev to be in the registry already, so the allocator
  never hands one to another resource.
  """

  @relative Path.join(["priv", "samen", "reserved_abbrevs.json"])
  @source Path.expand("../../../" <> @relative, __DIR__)
  @external_resource @source
  @reserved @source |> File.read!() |> Jason.decode!() |> Map.fetch!("abbrevs")

  # the suites whose resources become the framework's own, with their declared defaults
  @suites [Samen.Scopes.Approvals, Samen.Scopes.Identity, Samen.Scopes.Primitives]

  @doc "The committed `%{abbrev => framework resource name}`."
  @spec load() :: %{String.t() => String.t()}
  def load, do: @reserved

  @doc "What the file must hold: each suite's declared defaults."
  @spec expected() :: %{String.t() => String.t()}
  def expected do
    for suite <- @suites, {role, abbrev} <- suite.default_abbrevs(), into: %{} do
      {abbrev, inspect(Samen.Suite.Names.resource_module(suite, role))}
    end
  end

  @doc "The file's content for `expected/0`."
  @spec encode() :: String.t()
  def encode do
    rows = expected() |> Enum.sort() |> Enum.map_join(",\n", fn {abbrev, module} -> ~s(    "#{abbrev}": "#{module}") end)
    "{\n  \"abbrevs\": {\n" <> rows <> "\n  }\n}\n"
  end

  @doc "Write the file into the source tree."
  @spec write!() :: :ok
  def write!, do: File.write!(@source, encode())
end
