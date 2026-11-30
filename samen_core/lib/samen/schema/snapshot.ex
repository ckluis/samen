defmodule Samen.Schema.Snapshot do
  @moduledoc """
  The committed expected shape of a component's tables at one version: `priv/samen/schema/v<NN>.json`, a
  `Samen.Schema.Introspect` snapshot taken from an empty database after the step ran (ADR-055). Adoption compares a
  database's existing tables against it (`Samen.Schema.Adopt`); `Samen.Schema.V01Test` proves the file equals what
  the step builds, and `SAMEN_UPDATE_GOLDEN=1` rewrites it (a RELEASED step's file is never rewritten: the step is frozen).
  """

  @doc "The path of the snapshot file for `version`."
  @spec path(pos_integer()) :: String.t()
  def path(version) when is_integer(version) and version > 0 do
    Application.app_dir(:samen_core, Path.join(["priv", "samen", "schema", "v" <> String.pad_leading(Integer.to_string(version), 2, "0") <> ".json"]))
  end

  @doc "The expected `%{table => shape}` at `version`."
  @spec load!(pos_integer()) :: %{String.t() => map()}
  def load!(version) do
    version |> path() |> File.read!() |> Jason.decode!() |> Map.fetch!("tables")
  end

  @doc "The file's content for `tables` (what `SAMEN_UPDATE_GOLDEN=1` writes)."
  @spec encode(%{String.t() => map()}) :: String.t()
  def encode(tables), do: Jason.encode!(%{"tables" => tables}, pretty: true) <> "\n"
end
