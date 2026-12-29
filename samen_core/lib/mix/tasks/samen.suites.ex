defmodule Mix.Tasks.Samen.Suites do
  @shortdoc "Shows which suites of the framework this app has and which are off; --plan off <id> shows what would stop."

  @moduledoc """
  `mix samen.suites` prints every suite of the framework: whether the app lists it, whether it is on (`Samen.Suites`), what it needs,
  what needs it, and whether it is experimental. It then says whether the config can be followed, and exits non-zero when the app would refuse to start.

      mix samen.suites

  `--plan off <id>` prints what stops when a suite is switched off: its API types, its scans with the rows that are due, the jobs that wait
  in the queue, and the resources of the app that lead into it. It reads the database and changes nothing.

      mix samen.suites --plan off outreach
      mix samen.suites --plan off outreach --repo MyApp.Repo

  On a release without Mix, call `Samen.Suites.status/0` and `Samen.Suites.Plan.off/2` in the running app.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status
  alias Samen.Suites

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [plan: :string, repo: :string])
    request = request(opts[:plan], rest)
    Mix.Task.run("app.config")

    case request do
      :show ->
        print(show())
        Suites.boot_check!()

      {:off, id} ->
        {:ok, _} = Application.ensure_all_started(:ecto_sql)
        {:ok, _} = Application.ensure_all_started(:postgrex)
        repo = Status.resolve_repo(opts)
        Status.start_repo!(repo)
        id |> Suites.Plan.off(repo) |> Suites.Plan.lines() |> print()
    end
  rescue
    e in Suites.Refused -> Mix.raise(e.message)
  end

  defp print(lines), do: Enum.each(lines, fn line -> Mix.shell().info(line) end)

  @doc false
  @spec request(String.t() | nil, [String.t()]) :: :show | {:off, Suites.id()}
  def request(nil, []), do: :show

  def request("off", [name]) do
    case Enum.find(Suites.ids(), &(to_string(&1) == String.trim_leading(name, ":"))) do
      nil -> Mix.raise("no suite #{name} can be off. The suites that can: #{Enum.join(Suites.ids(), ", ")}")
      id -> {:off, id}
    end
  end

  def request(_plan, _rest), do: Mix.raise("pass nothing, or --plan off <id>")

  @doc false
  @spec show() :: [String.t()]
  def show do
    for suite <- Suites.status() do
      state =
        case suite do
          %{always_on: true} -> "always on"
          %{on: true} -> "on"
          %{present: true} -> "off"
          %{own_mounts: [_ | _] = domains} -> "on in #{Enum.map_join(domains, ", ", &inspect/1)}, which has no switch"
          _ -> "not in this app"
        end

      others = for {word, [_ | _] = ids} <- [needs: suite.needs, "needed by": suite.needed_by], do: ", #{word} #{Enum.join(ids, ", ")}"
      "#{String.pad_trailing(to_string(suite.id), 12)}#{state}#{others}#{if(Suites.experimental?(suite.id), do: ", experimental")}"
    end
  end
end
