defmodule Samen.Api.UnsupportedFilter do
  @moduledoc """
  Refuses `?filter[...]` on a JSON:API route that does not take one, with a 400 `invalid_filter`
  (the shape of `Samen.Api.QueryErrors`). A host mounts it ahead of its AshJsonApi router:

      plug(Samen.Api.UnsupportedFilter, router: MyWeb.Api.Router)
      plug(MyWeb.Api.Router)

  A resource exposed over JSON:API declares `derive_filter?(false)`: the filters of its lists are the arguments of its read
  actions. AshJsonApi drops a `filter` parameter such a route does not know and answers the whole list, which a caller
  cannot tell from a filtered one. This plug answers instead that the filter is not supported.

  The parameter passes when the route takes it: its action has a public argument named `filter`, or the resource derives
  its filters (a plain Ash resource that does not carry the Samen extension). A path the router does not serve, and an
  action that is not a read, pass too: the router answers them. The answer is fixed text and names neither the field nor
  the value the caller sent.
  """
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: Keyword.fetch!(opts, :router)

  @impl true
  def call(conn, router) do
    conn = fetch_query_params(conn)

    if is_map_key(conn.query_params, "filter") and unsupported?(match_route(router, conn.method, conn.path_info)),
      do: refuse(conn),
      else: conn
  end

  defp unsupported?(nil), do: false

  defp unsupported?({resource, route}) do
    case Ash.Resource.Info.action(resource, route.action) do
      %{type: :read} = action -> not (filter_argument?(action) or derives_filter?(resource, route))
      _other -> false
    end
  end

  defp filter_argument?(action), do: Enum.any?(action.arguments, &(&1.name == :filter and &1.public?))

  defp derives_filter?(resource, route), do: route.derive_filter? and json_api_info().derive_filter?(resource)

  # The same search, in the same order, as AshJsonApi's router: a domain's own routes, then its resources'.
  defp match_route(router, method, path) do
    Enum.find_value(router.domains(), fn domain ->
      case domain.json_api_match_route(method, path) do
        {:ok, resource, route, _params} -> {resource, route}
        :error -> match_resource_route(domain, method, path)
      end
    end)
  end

  defp match_resource_route(domain, method, path) do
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

  # `ash_json_api` is an optional dependency of samen_core: a host that mounts this plug has it.
  defp json_api_info, do: Module.concat(["AshJsonApi", "Resource", "Info"])

  defp refuse(conn) do
    {code, title, detail, parameter} = Samen.Api.QueryErrors.shape(Ash.Error.Query.InvalidFilterReference)

    error = %{
      "id" => Ash.UUID.generate(),
      "status" => "400",
      "code" => code,
      "title" => title,
      "detail" => detail,
      "source" => %{"parameter" => parameter}
    }

    conn
    |> put_resp_content_type("application/vnd.api+json", nil)
    |> send_resp(400, Jason.encode!(%{"errors" => [error], "jsonapi" => %{"version" => "1.0"}}))
    |> halt()
  end
end
