defmodule Samen.Schema.Snapshot do
  @moduledoc false
  # The committed expected shape of a component's tables at one version: `priv/samen/schema/v<NN>.json` for the `samen`
  # component, `priv/samen/schema/<component>/v<NN>.json` for another, a
  # `Samen.Schema.Introspect` snapshot taken from an empty database after the step ran (ADR-055). Adoption compares a
  # database's existing tables against it (`Samen.Schema.Adopt`); `Samen.Schema.V01Test` proves the file equals what
  # the step builds, and `SAMEN_UPDATE_GOLDEN=1` rewrites it (a RELEASED step's file is never rewritten: the step is frozen).

  @doc "The path of the snapshot file of `component` at `version`."
  @spec path(pos_integer(), String.t()) :: String.t()
  def path(version, component \\ "samen") when is_integer(version) and version > 0 do
    file = "v" <> String.pad_leading(Integer.to_string(version), 2, "0") <> ".json"
    own_directory = if component == "samen", do: [], else: [component]
    Application.app_dir(:samen_core, Path.join(["priv", "samen", "schema"] ++ own_directory ++ [file]))
  end

  @doc """
  The expected `%{table => shape}` of `component` at `version`. The file of a step that moves suites holds one such map for each
  group, written by role (`Samen.Schema.SuiteMove`): `%{group => %{"{role}_table" => shape}}`.
  """
  @spec load!(pos_integer(), String.t()) :: %{String.t() => map()}
  def load!(version, component \\ "samen") do
    version |> path(component) |> File.read!() |> Jason.decode!() |> Map.fetch!("tables")
  end

  @doc "The file's content for `tables` (what `SAMEN_UPDATE_GOLDEN=1` writes)."
  @spec encode(%{String.t() => map()}) :: String.t()
  def encode(tables), do: Jason.encode!(%{"tables" => tables}, pretty: true) <> "\n"
end
