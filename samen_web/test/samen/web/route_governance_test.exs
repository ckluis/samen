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

      samen_module_routes(:crm, Samen.WebTest.Crm, repo: Samen.WebTest.Repo)
    end

    scope "/ops" do
      pipe_through([:browser, :operator])
      live("/bare/:id", BarePage)
    end
  end

  # `CompaniesLive` passes outside its macro: its own `mount/3` resolves the organisation, and answers none without a mount.
  test "a page without a gate is open, a framework page that asks for nobody outside its macro too; every gated one passes" do
    assert %{checked: checked, violations: [bare, framework]} = RouteGovernance.report([Router])
    assert checked > 7
    assert bare =~ "GET /bare (Samen.Web.RouteGovernanceTest.BarePage"
    assert framework =~ "GET /accounts (Samen.Web.Operator.AccountsLive"
  end
end
