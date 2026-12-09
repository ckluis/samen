defmodule Samen.WebTest.HomeRootController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  # The generated app's `PageController.index/2`: one call into the framework's root page.
  def index(conn, _params),
    do: Samen.Web.Home.RootPage.render(conn, name: "Landing App", namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo)
end

defmodule Samen.WebTest.HomeRouter do
  @moduledoc """
  A REAL router for the signed-in landing proofs (`home_landing_test.exs`): the framework's sign-in routes with
  the host's landing label, the onboarding wizard with the generated app's labels, and the home page — the same
  macro calls a generated app's router makes, over the test host's Identity namespace.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @current_org_labels %{
    authn: {:app_env, :samen_web_security_test_host, :auth_required?},
    identity_namespace: Samen.WebTest.Operator
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
  end

  scope "/" do
    pipe_through(:browser)

    get("/", Samen.WebTest.HomeRootController, :index)

    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: %{tenant_landing: "/home"}
    )

    samen_onboarding_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
  end
end

defmodule Samen.WebTest.HomeEndpoint do
  @moduledoc """
  The endpoint of `Samen.WebTest.HomeRouter`. `server: false`: driven by `Phoenix.ConnTest` only.
  """
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)

  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])

  plug(Plug.Session,
    store: :cookie,
    key: "_samen_web_home_test",
    signing_salt: "home-landing-salt",
    same_site: "Lax"
  )

  plug(Samen.WebTest.HomeRouter)
end
