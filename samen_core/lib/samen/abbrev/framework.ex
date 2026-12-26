defmodule Samen.Abbrev.Framework do
  @moduledoc false
  # Which abbrevs are the framework's, and what the allocator refuses for them (ADR-062).
  #
  #   * **The kernel's** (`Samen.Suite.Reserved.kernel/0`): the prefixes of the tables every app gets from the framework. No other
  #     module can reserve one.
  #   * **The suites'** (`Samen.Suite.Reserved.load/0`): what a suite's resources use in a new app.
  #   * **`q??`**: every abbrev that starts with `q` is kept for tables a later release adds. A new resource of the framework gets
  #     one from the allocator, and an app never does, so a release cannot take a name an app has. That holds for the file of an app
  #     (`own_file: true`) also when the row names a framework's module: the app picked that name, the framework did not.
  #
  # An abbrev that a module has in the registry already stays its own: `Samen.AbbrevRegistry.validate_host/5` asks here only for a
  # new row. An app that brings a table it has under such a name states it with `carried_over: true`
  # (`mix samen.abbrev.reserve --carried-over`). That holds for `q??` and the suites, not for the kernel.

  alias Samen.Suite.Reserved

  @doc "Whether `abbrev` is one of those kept for later releases of the framework."
  @spec kept?(String.t()) :: boolean()
  def kept?("q" <> _), do: true
  def kept?(_abbrev), do: false

  @doc "The candidates for a new resource of the framework: every `q??`."
  @spec pool() :: [String.t()]
  def pool, do: for(b <- ?a..?z, c <- ?a..?z, do: <<?q, b, c>>)

  @doc "Every abbrev an app cannot newly reserve: the kernel's, the suites' and the pool."
  @spec closed() :: [String.t()]
  def closed, do: Map.keys(Reserved.kernel()) ++ Map.keys(Reserved.load()) ++ pool()

  @doc "Whether `owner` (a module name) is a module of the framework. Its test fixtures (`Samen.WebTest.*`, `Samen.*Test.*`) are not."
  @spec module?(String.t()) :: boolean()
  def module?("Samen." <> rest), do: not Enum.any?(String.split(rest, "."), &String.ends_with?(&1, "Test"))
  def module?(_owner), do: false

  @doc """
  Why `owner` may not newly reserve `abbrev`, or `nil`. `carried_over: true` states that the app has the table already.
  """
  @spec refusal(String.t(), String.t(), keyword()) :: String.t() | nil
  def refusal(abbrev, owner, opts \\ []) do
    kernel = Reserved.kernel()[abbrev]
    suite = Reserved.load()[abbrev]

    cond do
      owner in [kernel, suite] ->
        nil

      kernel ->
        "abbrev #{inspect(abbrev)} is a prefix of the framework's own tables (#{kernel}), not #{owner}'s to reserve. " <>
          "Pick a new, unused abbrev."

      opts[:carried_over] ->
        nil

      suite ->
        "abbrev #{inspect(abbrev)} is reserved for the framework's resource #{suite}, not #{owner}. " <> hint()

      kept?(abbrev) and (not module?(owner) or opts[:own_file] == true) ->
        "abbrev #{inspect(abbrev)} starts with q, and those are kept for tables a later release of the framework adds; " <>
          "#{owner} cannot reserve one. " <> hint()

      true ->
        nil
    end
  end

  defp hint do
    "Pick a new, unused abbrev. If the app's database has this table already, say so with `carried_over: true` " <>
      "(`mix samen.abbrev.reserve --carried-over`)."
  end
end
