defmodule Mix.Tasks.Samen.Verify.Openapi do
  @shortdoc "Verify openapi: the committed OpenAPI document is the one the API has now. Fails on any difference."

  @moduledoc """
  `mix samen.verify.openapi --router MyWeb.Api.Router --version v1` compares the committed `openapi.v1.json` with the
  document `Samen.Api.OpenApi.contract/2` builds from the routes the app serves, and fails (exit 1) on any difference,
  naming what differs. `mix samen.verify.api_contract` answers another question: whether a change BREAKS a client.

    * `--router Module` (required): the app's JSON:API router
    * `--version v1` (required): the document's version, and the default file name `openapi.<version>.json`
    * `--file path`: another file
    * `--prefix /api/v1`: where the API is mounted (default `/api/<version>`)
    * `--update`: write the file and exit 0

  A router that serves no route fails, with and without `--update`: an empty document would agree with itself for ever.
  """
  use Mix.Task

  alias Samen.Api.OpenApi

  @task_name "samen.verify.openapi"
  @shown 12

  @impl Mix.Task
  def run(args) do
    opts = Samen.Gen.Args.parse!(@task_name, args, router: :string, version: :string, file: :string, prefix: :string, update: :boolean)
    Mix.Task.run("app.start")
    version = opts[:version] || fail("--version is required (e.g. --version v1)")
    router = router!(opts[:router] || fail("--router is required (e.g. --router MyWeb.Api.Router)"))
    file = opts[:file] || "openapi.#{version}.json"

    live =
      case document(router, version: version, prefix: opts[:prefix] || "/api/#{version}") do
        {:ok, live} -> live
        {:error, message} -> fail(message)
      end

    cond do
      opts[:update] ->
        File.write!(file, OpenApi.encode!(live))
        IO.puts("#{@task_name}: wrote #{file}")

      not File.exists?(file) ->
        fail("#{file} does not exist. Create it with `mix #{@task_name} --router #{inspect(router)} --version #{version} --update`")

      true ->
        report(check(live, File.read!(file)), router, version, file)
    end
  end

  @doc "The live document, or `{:error, message}` for a router that serves no route."
  @spec document(module(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def document(router, opts) do
    case OpenApi.contract(router, opts) do
      %{"paths" => paths} when paths == %{} -> {:error, "#{inspect(router)} serves no JSON:API route, so there is nothing to describe"}
      live -> {:ok, live}
    end
  end

  @doc "`:ok`, or `{:error, places}` naming where the committed text and the live document differ."
  @spec check(map(), String.t()) :: :ok | {:error, [String.t()]}
  def check(live, committed) do
    with {:ok, stored} <- Jason.decode(committed), {:ok, now} <- live |> OpenApi.encode!() |> Jason.decode() do
      if stored == now, do: :ok, else: {:error, differences(stored, now, "")}
    else
      {:error, _} -> {:error, ["the file is not JSON"]}
    end
  end

  defp differences(%{} = stored, %{} = live, at) do
    for key <- Enum.uniq(Map.keys(stored) ++ Map.keys(live)) |> Enum.sort(),
        place <- key_difference(Map.fetch(stored, key), Map.fetch(live, key), at <> "/" <> String.replace(key, "/", "~1")),
        do: place
  end

  defp differences(same, same, _at), do: []
  defp differences(_stored, _live, at), do: ["#{at}: changed"]

  defp key_difference({:ok, stored}, {:ok, live}, at), do: differences(stored, live, at)
  defp key_difference(:error, {:ok, _}, at), do: ["#{at}: in the API, not in the file"]
  defp key_difference({:ok, _}, :error, at), do: ["#{at}: in the file, not in the API"]

  defp report(:ok, _router, version, _file), do: IO.puts("#{@task_name} --version #{version}: OK, the document is the API's.")

  defp report({:error, places}, router, version, file) do
    more = if length(places) > @shown, do: ["and #{length(places) - @shown} more"], else: []

    fail(
      "#{file} is not the document of the API this app serves:\n" <>
        Enum.map_join(Enum.take(places, @shown) ++ more, "\n", &("  " <> &1)) <>
        "\nIf the API is right, write the file again: mix #{@task_name} --router #{inspect(router)} --version #{version} --update"
    )
  end

  defp router!(name) do
    router = Module.concat([name])

    if Code.ensure_loaded?(router) and function_exported?(router, :domains, 0),
      do: router,
      else: fail("#{name} is not a JSON:API router (a module that uses AshJsonApi.Router)")
  end

  defp fail(message) do
    IO.puts("FAIL: #{@task_name}: #{message}")
    :erlang.halt(1)
  end
end
