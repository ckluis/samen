defmodule Samen.Web.RouteGovernanceTest do
  @moduledoc """
  `mix samen.verify.routes` on real LiveView routes: which pages count as gated, and which are open. The rules for plain
  routes and for the written exceptions are proven in `samen_core/test/wrong_moves_test.exs`.
  """
  use ExUnit.Case, async: true

  alias Samen.Lint.RouteGovernance

  defmodule BarePage do
    use Phoenix.LiveView
    def mount(_params, _session, socket), do: {:ok, socket}
    def render(assigns), do: ~H""
  end

  defmodule HookedPage do
    use Phoenix.LiveView
    on_mount({Samen.Web.TenantAuthz, :require_tenant})
    def mount(_params, _session, socket), do: {:ok, socket}
    def render(assigns), do: ~H""
  end

  defmodule ResolvingPage do
    use Phoenix.LiveView
    alias Samen.Web.CurrentOrg

    def mount(params, session, socket),
      do: {:ok, Phoenix.Component.assign(socket, org_id: CurrentOrg.resolve(Samen.Web.Mount.from_session(session), params, session))}

    def render(assigns), do: ~H""
  end

  defmodule Router do
    use Phoenix.Router, helpers: false
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    pipeline :operator do
      plug(Samen.Web.AuthGate, otp_app: :samen_web)
    end

    pipeline :browser do
      plug(:accepts, ["html"])
    end

    scope "/" do
      pipe_through(:browser)
      live("/bare", BarePage)
      live("/accounts", Samen.Web.Operator.AccountsLive)
      live("/companies", Samen.Web.CRM.CompaniesLive)
      live("/hooked", HookedPage)
      live("/resolving", ResolvingPage)

      live_session :gated, on_mount: [{Samen.Web.TenantAuthz, :require_tenant}] do
        live("/gated", BarePage)
      end

      samen_module_routes(:crm, Samen.Scopes.Crm, repo: Samen.WebTest.Repo)
    end

    scope "/ops" do
      pipe_through([:browser, :operator])
      live("/bare/:id", BarePage)
    end
  end

  defmodule HandWritten do
    use Phoenix.Controller, formats: [:html]
    def show(conn, _params), do: conn
  end

  defmodule Host do
    use Phoenix.Router, helpers: false
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    pipeline :browser do
      plug(:accepts, ["html"])
      plug(:fetch_session)
      plug(Samen.Web.Language)
    end

    pipeline :english do
      plug(:accepts, ["html"])
    end

    pipeline :program do
      plug(:accepts, ["json"])
    end

    scope "/" do
      pipe_through(:browser)
      samen_auth_routes(namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo)
      get("/page", HandWritten, :show)

      live_session :open, on_mount: [{Samen.Web.Language, :page}] do
        live("/open", BarePage)
      end

      live("/forgotten", BarePage)
    end

    scope "/english" do
      pipe_through(:english)
      get("/page", HandWritten, :show)
      post("/page", HandWritten, :show)
      live("/gated", HookedPage)
    end

    scope "/program" do
      pipe_through(:program)
      get("/data", HandWritten, :show)
    end

    get("/bytes", HandWritten, :show)
  end

  test "a page that does not set the language of who reads it is named; what a program asks, and what is posted, are not" do
    assert [live, plain] = RouteGovernance.without_language([Host])
    assert live =~ "GET /forgotten (Samen.Web.RouteGovernanceTest.BarePage"
    assert live =~ "on_mount: [{Samen.Web.Language, :page}]"
    assert plain =~ "GET /english/page (Samen.Web.RouteGovernanceTest.HandWritten :show"
    assert plain =~ "plug(Samen.Web.Language)"
  end

  # `CompaniesLive` passes outside its macro: its own `mount/3` resolves the organisation, and answers none without a mount.
  test "a page without a gate is open, a framework page that asks for nobody outside its macro too; every gated one passes" do
    assert %{checked: checked, violations: [bare, framework]} = RouteGovernance.report([Router])
    assert checked > 7
    assert bare =~ "GET /bare (Samen.Web.RouteGovernanceTest.BarePage"
    assert framework =~ "GET /accounts (Samen.Web.Operator.AccountsLive"
  end
end
