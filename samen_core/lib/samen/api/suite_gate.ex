defmodule Samen.Api.SuiteGate do
  @moduledoc """
  Answers a JSON:API path of a suite that is off (`Samen.Suites`) like a path that does not exist: 404 `no_route_found`. An app mounts
  it in its API endpoint, after the plug that reads the key and before the ones that look at the query:

      plug(MyWeb.Api.KeyAuthPlug)
      plug(Samen.Api.SuiteGate, router: MyWeb.Api.Router)

  A path belongs to the suite of its resource; one that goes over a relationship belongs to the suite of the other end as well. The
  operator organisation's key still reaches the suites it goes on with (`Samen.Suites.on_for?/3`).

  Without this plug such a request is refused by the resource's policy, with 403.
  """
  @behaviour Plug

  alias Samen.Api.RouteMatch
  alias Samen.Suites

  @impl true
  def init(opts), do: Keyword.fetch!(opts, :router)

  @impl true
  def call(conn, router) do
    with [_ | _] <- Suites.off(),
         {resource, route} <- RouteMatch.match_route(router, conn.method, conn.path_info),
         actor = Ash.PlugHelpers.get_actor(conn),
         false <- Enum.all?(resources(resource, route), &served?(&1, actor)) do
      # the answer of the router itself to a path it does not know (`ash_json_api` is an optional dependency of samen_core)
      Module.concat(["AshJsonApi", "Controllers", "NoRouteFound"]).call(conn, [])
    else
      _served_or_unknown -> conn
    end
  end

  @doc false
  # The resources a route needs: its own, and the other end of the relationship it goes over.
  def resources(resource, route) do
    case route |> Map.get(:relationship) |> then(&(&1 && Ash.Resource.Info.relationship(resource, &1))) do
      nil -> [resource]
      %{destination: destination} -> [resource, destination]
    end
  end

  defp served?(resource, actor), do: Suites.on?(resource) or Suites.on_for?(resource, actor, AshPostgres.DataLayer.Info.repo(resource, :read))
end
