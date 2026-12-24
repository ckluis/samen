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
  the host's landing label, the onboarding wizard with the generated app's labels, the home page and the plan page — the same
  macro calls a generated app's router makes, over the test host's Identity namespace.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  # The host these mounts belong to is the fictional app `Samen.WebTest.SecurityHost` arms and disarms, so the
  # posture is set by each test, never by unset global config.
  @current_org_labels %{
    otp_app: Samen.WebTest.SecurityHost.otp_app(),
    authn: {:app_env, Samen.WebTest.SecurityHost.otp_app(), :auth_required?},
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
      labels: %{tenant_landing: "/home", otp_app: Samen.WebTest.SecurityHost.otp_app()}
    )

    samen_onboarding_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    samen_plan_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@current_org_labels, :operator_org_id, "0f000000-0000-4000-8000-0000000000bb")
    )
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
