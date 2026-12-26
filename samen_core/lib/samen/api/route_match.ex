defmodule Samen.Api.RouteMatch do
  @moduledoc false
  # The JSON:API route a request is for, found as AshJsonApi's router finds it: a domain's own routes first, then its resources'.

  @doc "The resource and the route of `router` that serve `method` and `path` (the segments after the prefix), or `nil`."
  @spec match_route(module(), String.t(), [String.t()]) :: {module(), map()} | nil
  def match_route(router, method, path) do
    Enum.find_value(router.domains(), fn domain ->
      case domain.json_api_match_route(method, path) do
        {:ok, resource, route, _params} -> {resource, route}
        :error -> of_resources(domain, method, path)
      end
    end)
  end

  defp of_resources(domain, method, path) do
    domain
    |> Ash.Domain.Info.resources()
    |> Enum.filter(&(Module.concat(["AshJsonApi", "Resource"]) in Spark.extensions(&1)))
    |> Enum.find_value(fn resource ->
      case resource.json_api_match_route(method, path) do
        {:ok, route, _params} -> {resource, route}
        :error -> nil
      end
    end)
  end
end
