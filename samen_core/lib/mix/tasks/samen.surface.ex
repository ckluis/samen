defmodule Mix.Tasks.Samen.Surface do
  @moduledoc false
  # The public surface of the package in the current directory (`Samen.Surface`, docs/compatibility.md). For the packages of this
  # repository, not for an app:
  #
  #     mix samen.surface            compare the committed list with the code
  #     mix samen.surface --write    write the list of now
  #     mix samen.surface --freeze   write it as what the version in mix.exs promises (part of a release)

  use Mix.Task

  alias Samen.Surface

  @requirements ["app.config"]

  @impl Mix.Task
  def run(argv) do
    config = Mix.Project.config()
    root = File.cwd!()
    now = Surface.entries(config[:app], root)
    file = if File.exists?(Surface.path(root)), do: Surface.read!(root), else: %{frozen: nil, entries: MapSet.new()}

    case argv do
      [] -> file |> Surface.check(now, config[:version]) |> report(file)
      ["--write"] -> file |> Surface.update(now, config[:version]) |> write(root)
      ["--freeze"] -> file |> Surface.freeze(now, config[:version]) |> write(root)
      _ -> Mix.raise("mix samen.surface takes --write or --freeze, or nothing")
    end
  end

  defp report({:ok, difference}, file) do
    state = if file.frozen, do: "frozen at #{file.frozen}", else: "open: nothing is promised yet"
    Mix.shell().info("samen.surface: #{MapSet.size(file.entries)} entries, #{state}; #{length(difference.new)} new, #{length(difference.gone)} gone")
  end

  defp report({:error, reason}, _file), do: Mix.raise("samen.surface: " <> reason)

  defp write({:ok, file}, root) do
    File.mkdir_p!(Path.dirname(Surface.path(root)))
    File.write!(Surface.path(root), Surface.encode(file))
    Mix.shell().info("samen.surface: wrote #{MapSet.size(file.entries)} entries to #{Surface.path(root)}")
  end

  defp write({:error, reason}, _root), do: Mix.raise("samen.surface: " <> reason)
end
