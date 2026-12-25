defmodule Samen.Abbrev.Extract do
  @moduledoc false
  # The rows of one app, out of the registry it shared with others, into a file of its own (ADR-062, upgrade step D85).
  # `mix samen.abbrev.extract` is the command.

  alias Samen.Abbrev.{Allocator, Framework}
  alias Samen.AbbrevRegistry

  @doc "The rows `owners` (module names, each with everything below it) have in the registry at `from`, from every namespace of it."
  @spec rows!(Path.t(), [String.t()]) :: %{String.t() => String.t()}
  def rows!(from, owners) do
    %{global: global, hosts: hosts} = AbbrevRegistry.load_namespaced(from)
    all = for map <- [global | Map.values(hosts)], {abbrev, module} <- map, owner = Enum.find(owners, &below?(module, &1)), do: {abbrev, module, owner}

    for owner <- owners, not Enum.any?(all, &(elem(&1, 2) == owner)), do: raise(ArgumentError, "#{from} has no row of #{owner}")

    for {abbrev, rows} <- Enum.group_by(all, &elem(&1, 0), &elem(&1, 1)), into: %{} do
      case Enum.uniq(rows) do
        [module] -> {abbrev, module}
        modules -> raise ArgumentError, "#{from} gives #{inspect(abbrev)} to #{Enum.join(Enum.sort(modules), " and to ")}: which table has it?"
      end
    end
  end

  defp below?(module, owner), do: module == owner or String.starts_with?(module, owner <> ".")

  @doc "Write `rows` as the file of `app` at `to`. Rows the file has already stay. Refuses before anything is written; returns all rows."
  @spec write!(Path.t(), String.t(), %{String.t() => String.t()}, %{module() => String.t()}) :: %{String.t() => String.t()}
  def write!(to, app, rows, compiled \\ %{}) do
    have = existing!(to, app)
    all = Map.merge(have, rows)

    problems =
      for({abbrev, owner} <- Enum.sort(have), rows[abbrev] not in [nil, owner], do: "#{to} gives #{inspect(abbrev)} to #{owner}, and the registry to #{rows[abbrev]}") ++
        for({abbrev, owner} <- Enum.sort(all), reason = kernel(abbrev, owner), do: reason) ++
        for({module, abbrev} <- Enum.sort(compiled), all[abbrev] != inspect(module), do: "#{inspect(module)} uses #{inspect(abbrev)}, and no row says so")

    if problems != [], do: raise(ArgumentError, Enum.join(problems, "\n"))
    :ok = Allocator.write_own!(to, app, all)
    all
  end

  defp existing!(to, app) do
    with {:ok, text} <- File.read(to) do
      case Jason.decode!(text) do
        %{"app" => other} when other != app -> raise ArgumentError, "#{to} is the registry of #{other}, not of #{app}"
        %{"hosts" => _} -> raise ArgumentError, "#{to} is a registry that several apps share, not the file of one"
        %{"abbrevs" => rows} -> rows
      end
    else
      {:error, :enoent} -> %{}
      {:error, reason} -> raise ArgumentError, "#{to}: #{:file.format_error(reason)}"
    end
  end

  # the kernel's tables are in every app's database, so no table of an app can have one of their prefixes
  defp kernel(abbrev, owner) do
    if Framework.refusal(abbrev, owner, carried_over: true),
      do: "#{inspect(abbrev)} is the prefix of #{Samen.Suite.Reserved.kernel()[abbrev]}, one of the framework's own tables, and #{owner} has it too"
  end

  @doc "The resources compiled into `ebin`, with the abbrev each uses; a framework resource, and one that cannot be loaded, is left out."
  @spec compiled(Path.t()) :: %{module() => String.t()}
  def compiled(ebin) do
    for beam <- Path.wildcard(Path.join(ebin, "Elixir.*.beam")),
        module = beam |> Path.basename(".beam") |> String.to_atom(),
        not Framework.module?(inspect(module)),
        Code.ensure_loaded?(module) and Spark.Dsl.is?(module, Ash.Resource),
        abbrev = Samen.Info.abbrev(module),
        is_binary(abbrev),
        into: %{},
        do: {module, abbrev}
  end
end
