defmodule Samen.WebTest.OperatorSignInRouter do
  @moduledoc """
  A REAL router with the generated app's operator wiring: the framework sign-in routes, the home page, and the operator
  console behind `Samen.Web.AuthGate` (with the Identity namespace) and the `:operator_org_member_role` authority, over
  a CSRF pipeline as a generated router has.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @otp_app Samen.WebTest.SecurityHost.otp_app()

  @current_org_labels %{
    otp_app: @otp_app,
    authn: {:app_env, @otp_app, :auth_required?},
    identity_namespace: Samen.WebTest.Operator
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:protect_from_forgery)
  end

  pipeline :require_authenticated_operator do
    plug(Samen.Web.AuthGate, otp_app: @otp_app, namespace: Samen.WebTest.Operator)
  end

  scope "/" do
    pipe_through(:browser)

    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: %{tenant_landing: "/home", otp_app: @otp_app}
    )

    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    # The organisation switch under a path of its own (this host serves no `/session/org`, which a console test relies on).
    samen_session_routes(namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels, path: "/switch/org")
  end

  scope "/" do
    pipe_through([:browser, :require_authenticated_operator])

    samen_operator_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      records: [domain: Samen.WebTest.Records, resource: Samen.WebTest.Records.Item],
      labels: %{
        otp_app: @otp_app,
        operator_workspace: "Test Ops",
        operator_authority: {Samen.Web.Operator.Authz, :operator_org_member_role, [@otp_app, Samen.WebTest.Operator]},
        identity_namespace: Samen.WebTest.Operator,
        tenant_landing: "/home"
      }
    )
  end

  # The same console, mounted WITHOUT the conn-level `AuthGate`: a request reaches the controller actions on the strength
  # of the authority they derive themselves (`Samen.Web.Operator.AccountController`), not of the gate in front of them.
  scope "/" do
    pipe_through([:browser])

    samen_operator_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      path: "/operator-bare",
      session_name: :samen_operator_bare,
      # the resource whose policy lets reads through: only the screen's own organisation filter holds the boundary
      records: [domain: Samen.WebTest.Records, resource: Samen.WebTest.Records.Loose],
      labels: %{
        otp_app: @otp_app,
        operator_authority: {Samen.Web.Operator.Authz, :operator_org_member_role, [@otp_app, Samen.WebTest.Operator]},
        identity_namespace: Samen.WebTest.Operator,
        tenant_landing: "/home"
      }
    )
  end

  # The same console with an authority that can answer another operator role: the one a test names (`:test_console_role`)
  # for a person the real authority admits, the real answer otherwise.
  scope "/" do
    pipe_through([:browser])

    samen_operator_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      path: "/operator-roles",
      session_name: :samen_operator_roles,
      records: [domain: Samen.WebTest.Records, resource: Samen.WebTest.Records.Item],
      labels: %{
        otp_app: @otp_app,
        operator_authority: {Samen.WebTest.OperatorSignInRouter, :console_role, []},
        identity_namespace: Samen.WebTest.Operator
      }
    )
  end

  def console_role(principal) do
    with role when role != nil <- Samen.Web.Operator.Authz.operator_org_member_role(@otp_app, Samen.WebTest.Operator, principal),
         do: Application.get_env(:samen_web, :test_console_role, role)
  end
end

defmodule Samen.WebTest.OperatorOtherPathRouter do
  @moduledoc "A router that mounts the operator console under another path (`/ops`), for the walk's completeness proof."
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  pipeline :browser do
    plug(:accepts, ["html"])
  end

  scope "/" do
    pipe_through(:browser)

    samen_operator_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      path: "/ops",
      labels: %{operator_authority: {Samen.Web.Operator.Authz, :operator_org_member_role, [:samen_web_security_test_host, Samen.WebTest.Operator]}}
    )
  end
end

defmodule Samen.WebTest.OperatorSignInEndpoint do
  @moduledoc "The endpoint of `Samen.WebTest.OperatorSignInRouter`. `server: false`: driven by `Phoenix.ConnTest` only."
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)

  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])

  plug(Plug.Session,
    store: :cookie,
    key: "_samen_web_operator_signin_test",
    signing_salt: "operator-signin-salt",
    same_site: "Lax"
  )

  plug(Samen.WebTest.OperatorSignInRouter)
end
