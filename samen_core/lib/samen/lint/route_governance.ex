defmodule Samen.Lint.RouteGovernance do
  @moduledoc false
  # Which routes of an app are open to somebody who is not signed in (`mix samen.verify.routes`).
  #
  # The route macros of `Samen.Web.Router` carry their own gate. A route written by hand does not, and works the same whether or
  # not it checks who is asking. A route passes when one of these holds:
  #
  #   1. it goes to a controller, plug or page of the framework (a page also needs the framework's mount in its `live_session`);
  #   2. its page runs a gate before it renders: `Samen.Web.TenantAuthz`, `Samen.Web.Operator.Authz` or
  #      `Samen.Web.Auth` in `on_mount`, of its `live_session` or of the page itself;
  #   3. its page takes the organisation from the signed session: its `mount/3` calls `Samen.Web.CurrentOrg.resolve/3`, as the
  #      pages of `mix samen.gen.resource --live` do;
  #   4. it goes through a pipeline that holds the plug `Samen.Web.AuthGate`.
  #
  # An app's own gate, a plug or an `on_mount` module, counts when the app names it:
  # `config :samen_core, :route_gates, [MyAppWeb.RequirePartner]`.
  #
  # Not seen: what a gate or a controller does inside, a plug in the endpoint before the router, and the routes behind a
  # `forward` to a router of another kind (the JSON:API router): the forward itself is one route here.
  #
  # ## The language of a page
  #
  # In an app that offers two or more languages (`Samen.Languages`) each page sets the one it is in, `without_language/1`: a LiveView by a hook
  # of its `live_session` or its own (the three above, or `Samen.Web.Language`), and a route through a pipeline that accepts HTML by
  # the plug `Samen.Web.Language` in one of its pipelines. A page without it would be in the app's default, whoever reads it.
  #
  # ## Exceptions
  #
  # A route that is public on purpose, or guarded in a way this check cannot see, is written down with its reason:
  #
  #     config :samen_core, :public_routes, %{
  #       "GET /healthz" => "the load balancer asks it; it answers ok and nothing else",
  #       "* /api/v1" => "the API checks the key itself, in its endpoint"
  #     }
  #
  # The gate prints each one. A blank reason, a route the app does not have, or one that passes without the entry, fails.

  alias Samen.Lint.ModuleSource

  # By name: samen_core does not depend on samen_web.
  @page_gates [Samen.Web.TenantAuthz, Samen.Web.Operator.Authz, Samen.Web.Auth]
  @pipeline_gates [Samen.Web.AuthGate]
  @language Samen.Web.Language
  @current_org Samen.Web.CurrentOrg
  @framework_apps [:samen_core, :samen_web]

  @type report :: %{checked: non_neg_integer(), violations: [String.t()], exceptions: [{String.t(), String.t()}]}

  @doc "The Phoenix routers among `modules`."
  @spec routers([module()]) :: [module()]
  def routers(modules) do
    Enum.filter(modules, &(Code.ensure_loaded?(&1) and function_exported?(&1, :__routes__, 0) and function_exported?(&1, :__match_route__, 3)))
  end

  @doc "Judge every route of `routers` against the written `exceptions`."
  @spec report([module()], %{String.t() => String.t()}) :: report()
  def report(routers, exceptions \\ %{}) do
    gates = Application.get_env(:samen_core, :route_gates, [])

    routes =
      for router <- routers, pipelines = pipelines(router, &gate_plug?(&1, &2, @pipeline_gates ++ gates)), route <- router.__routes__() do
        {key(route), route, router, governed?(route, router, pipelines, gates)}
      end

    open = for {key, route, router, false} <- routes, uniq: true, do: {key, route, router}
    open_keys = MapSet.new(open, &elem(&1, 0))
    {valid, bad} = exceptions |> Enum.sort() |> Enum.split_with(fn {key, why} -> reason?(why) and key in open_keys end)
    all_keys = MapSet.new(routes, &elem(&1, 0))

    %{
      checked: length(routes),
      violations:
        for({key, route, router} <- open, not Map.has_key?(exceptions, key), do: violation(key, route, router)) ++
          Enum.map(bad, &bad_exception(&1, all_keys)),
      exceptions: valid
    }
  end

  @doc "The pages of `routers` that do not set the language of who reads them, each with what to do."
  @spec without_language([module()]) :: [String.t()]
  def without_language(routers) do
    for router <- routers,
        html = pipelines(router, &html_plug?/2),
        set = pipelines(router, &gate_plug?(&1, &2, [@language])),
        route <- router.__routes__(),
        page?(route, router, html) and not language?(route, router, set),
        uniq: true,
        do:
          "#{key(route)} (#{target(route)}, #{inspect(router)}) does not set the language of who reads it, and this app offers more than one: " <>
            "put `plug(Samen.Web.Language)` in its pipeline after `fetch_session`, or for a LiveView " <>
            "`on_mount: [{Samen.Web.Language, :page}], session: {Samen.Web.Language, :page_session, [%{}]}` in its `live_session` when nobody has to be signed in"
  end

  defp page?(%{metadata: %{phoenix_live_view: _}}, _router, _html), do: true
  defp page?(%{verb: :get} = route, router, html), do: not framework?(route.plug) and piped?(route, router, html)
  defp page?(_route, _router, _html), do: false

  defp language?(%{metadata: %{phoenix_live_view: {page, _, _, session}}}, _router, _set) do
    hooks = @page_gates ++ [@language]
    hooked?(session |> Map.get(:extra, %{}) |> Map.get(:on_mount, []), hooks) or hooked?(page_hooks(page), hooks)
  end

  defp language?(route, router, set), do: piped?(route, router, set)

  defp html_plug?({:plug, _, [:accepts, formats]}, _aliases), do: is_list(formats) and "html" in formats
  defp html_plug?(_, _), do: false

  @doc "How a route is named in the config: `GET /path`, or `* /path` for a forward or a route of any method."
  @spec key(map()) :: String.t()
  def key(%{verb: verb, path: path}), do: "#{verb |> to_string() |> String.upcase()} #{path}"

  defp governed?(%{metadata: %{phoenix_live_view: live}} = route, router, pipelines, gates) do
    {page, _action, _opts, session} = live
    extra = Map.get(session, :extra, %{})
    page_gates = @page_gates ++ gates

    (framework?(page) and mounted?(extra)) or
      hooked?(Map.get(extra, :on_mount, []), page_gates) or
      hooked?(page_hooks(page), page_gates) or
      resolves_org?(page) or
      piped?(route, router, pipelines)
  end

  defp governed?(route, router, pipelines, _gates), do: framework?(route.plug) or piped?(route, router, pipelines)

  defp framework?(module), do: Application.get_application(module) in @framework_apps

  defp mounted?(%{session: %{"samen_mount" => _}}), do: true
  defp mounted?(%{session: {_, _, _}}), do: true
  defp mounted?(_), do: false

  defp hooked?(hooks, gates), do: Enum.any?(hooks, fn hook -> match?(%{id: {_, _}}, hook) and elem(hook.id, 0) in gates end)

  defp page_hooks(page) do
    if Code.ensure_loaded?(page) and function_exported?(page, :__live__, 0),
      do: page.__live__() |> Map.get(:lifecycle, %{}) |> Map.get(:mount, []),
      else: []
  end

  defp resolves_org?(page) do
    with {:ok, source} <- ModuleSource.read(page) do
      Enum.any?(ModuleSource.clauses(source), fn clause ->
        clause.name == :mount and length(clause.args) == 3 and calls?(clause.body, source.aliases, @current_org, :resolve)
      end)
    else
      _ -> false
    end
  end

  defp calls?(ast, aliases, module, fun) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {{:., _, [target, ^fun]}, _, args} = node, found when is_list(args) and length(args) == 3 ->
          {node, found or ModuleSource.resolve(target, aliases) == module}

        node, found ->
          {node, found}
      end)

    found
  end

  # The pipelines of the router that hold a plug `holds?` takes, read from its source: a compiled router does not say what is in one.
  defp pipelines(router, holds?) do
    with {:ok, source} <- ModuleSource.read(router) do
      for {:pipeline, _, [name, [{:do, body} | _]]} <- ModuleSource.top_level(source.ast),
          Enum.any?(ModuleSource.top_level(body), &holds?.(&1, source.aliases)),
          do: name
    else
      _ -> []
    end
  end

  defp gate_plug?({:plug, _, [plug | _]}, aliases, gates), do: ModuleSource.resolve(plug, aliases) in gates
  defp gate_plug?(_, _, _), do: false

  defp piped?(_route, _router, []), do: false
  defp piped?(route, router, pipelines), do: Enum.any?(pipe_through(route, router), &(&1 in pipelines))

  # `__routes__/0` leaves the pipelines out; the match of a path has them. A parameter is filled with a word no literal
  # segment has, and the matched route must be this one (an earlier route may take the same path).
  defp pipe_through(%{verb: verb, path: path}, router) do
    method = if verb == :*, do: "GET", else: verb |> to_string() |> String.upcase()
    segments = for s <- String.split(path, "/", trim: true), do: if(s =~ ~r/[:*]/, do: "samen-route-check", else: s)

    case router.__match_route__(method, segments, "localhost") do
      {%{route: ^path, pipe_through: pipes}, _, _, _} -> List.wrap(pipes)
      _ -> []
    end
  end

  defp violation(key, route, router) do
    "#{key} (#{target(route)}, #{inspect(router)}) is open to anybody: no gate checks who is asking — mount it with a " <>
      "`samen_*_routes` macro, put a page in a `live_session` with `on_mount: [{Samen.Web.TenantAuthz, :require_tenant}]`, or " <>
      "send it through a pipeline with `plug Samen.Web.AuthGate`. If it is public on purpose, say why in " <>
      "`config :samen_core, :public_routes, %{#{inspect(key)} => \"why\"}`"
  end

  defp target(%{metadata: %{phoenix_live_view: {page, _, _, _}}}), do: inspect(page)
  defp target(%{plug: plug, plug_opts: action}) when is_atom(action), do: "#{inspect(plug)} #{inspect(action)}"
  defp target(%{plug: plug}), do: inspect(plug)

  defp reason?(why), do: is_binary(why) and String.trim(why) != ""

  defp bad_exception({key, why}, all_keys) do
    head = "config :public_routes names #{inspect(key)}"

    cond do
      key not in all_keys -> "#{head}, which is no route of this app — remove the entry"
      not reason?(why) -> "#{head} without a reason — write why it may be public"
      true -> "#{head}, but that route has a gate — remove the entry"
    end
  end
end
