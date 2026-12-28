# The generated app's `/menu` page (`<App>Web.HomeLive`) and the module with its texts (`<App>.Gettext`), from the generator's own templates for
# the module `Samen.WebTest` (-> `Samen.WebTestWeb.HomeLive`), compiled here, ahead of the router that routes the page.
for template <- [Samen.Gen.Templates.gettext_ex(), Samen.Gen.Templates.home_live_ex()] do
  Code.compile_string(
    Samen.Gen.App.render(template, %{
      "module" => "Samen.WebTest",
      "otp_app" => "samen_web_security_test_host",
      "menu_nav_items" => ~s(                <.nav_item label="Files" href={"/files?org=\#{@org_q}"} />)
    })
  )
end

defmodule Samen.WebTest.AccountFooterRouter do
  @moduledoc """
  A REAL router for the account-footer and dead-link proofs (`account_footer_test.exs`, `no_dead_links_test.exs`): the
  framework sign-in routes, the setup wizard, the home page and every tenant module surface a generated app can mount,
  each through its route macro and over the host's CSRF pipeline (`protect_from_forgery`, as a generated router has),
  so a sign-out form's token is checked for real.

  This router mounts every surface; `Samen.WebTest.AccountFooterSubsetRouter` mounts a subset, so the proofs can tell a
  mounted surface from a missing one. Neither carries a list of what it mounts: the sidebars ask the router.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @current_org_labels %{
    otp_app: Samen.WebTest.SecurityHost.otp_app(),
    authn: {:app_env, Samen.WebTest.SecurityHost.otp_app(), :auth_required?},
    identity_namespace: Samen.WebTest.Operator
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser)

    # the generated app's `/`: the signed-out page, which sends a signed-in person to /home (the wizard's "Go to your
    # workspace" link points here)
    get("/", Samen.WebTest.HomeRootController, :index)

    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: %{tenant_landing: "/home", otp_app: Samen.WebTest.SecurityHost.otp_app()}
    )

    samen_onboarding_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    samen_module_routes(:crm, Samen.Scopes.Crm, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_module_routes(:billing, Samen.WebTest.Billing, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    samen_module_routes(:support, Samen.WebTest.Support,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@current_org_labels, :kb_namespace, Samen.Scopes.Cms)
    )

    samen_module_routes(:marketing, Samen.Scopes.Marketing,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@current_org_labels, :crm_namespace, Samen.Scopes.Crm)
    )

    samen_module_routes(:work, Samen.Scopes.Work, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_notifications_routes(:notifications, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_files_routes(:files, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_flags_routes(:flags, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_search_routes(:search, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_automation_routes(:automation, Samen.WebTest.Automation, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_settings_routes(:settings, Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels, spine_totp: true)
    samen_csv_routes(:csv, Samen.Scopes.Crm, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_ai_routes(:ai, Samen.Scopes.Crm, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_tenant_analytics_routes(Samen.Scopes.Crm, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_chat_routes(:chat, Samen.Scopes.Chat, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    # A generated app's `/menu` (`<App>Web.HomeLive`), rendered from the generator's own template and compiled in
    # `test_helper.exs`: a plain `live` route in the browser scope, as the generated router declares it.
    live("/menu", Samen.WebTestWeb.HomeLive)
  end
end

defmodule Samen.WebTest.AccountFooterEndpoint do
  @moduledoc """
  The endpoint of `Samen.WebTest.AccountFooterRouter`. `server: false`: driven by `Phoenix.ConnTest` only.
  """
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)

  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])

  plug(Plug.Session,
    store: :cookie,
    key: "_samen_web_account_footer_test",
    signing_salt: "account-footer-salt",
    same_site: "Lax"
  )

  plug(Samen.WebTest.AccountFooterRouter)
end

defmodule Samen.WebTest.AccountFooterSubsetRouter do
  @moduledoc """
  The router of an app that mounts a SUBSET, and its auth routes under another sign-out path: billing and the inbox are mounted, CRM, support, marketing, automation and search
  are not. Its sidebars must name only what is mounted.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @current_org_labels %{
    otp_app: Samen.WebTest.SecurityHost.otp_app(),
    authn: {:app_env, Samen.WebTest.SecurityHost.otp_app(), :auth_required?},
    identity_namespace: Samen.WebTest.Operator
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser)

    # the generated app's `/`: the signed-out page, which sends a signed-in person to /home (the wizard's "Go to your
    # workspace" link points here)
    get("/", Samen.WebTest.HomeRootController, :index)

    # The auth routes under another sign-out path: the Sign out form must post THERE.
    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      logout_path: "/account/sign-out",
      labels: %{tenant_landing: "/home", otp_app: Samen.WebTest.SecurityHost.otp_app()}
    )

    samen_onboarding_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_module_routes(:billing, Samen.WebTest.Billing, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_notifications_routes(:notifications, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
  end
end

defmodule Samen.WebTest.AccountFooterSubsetEndpoint do
  @moduledoc "The endpoint of `Samen.WebTest.AccountFooterSubsetRouter`. `server: false`."
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)

  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])

  plug(Plug.Session,
    store: :cookie,
    key: "_samen_web_account_footer_subset_test",
    signing_salt: "account-footer-subset-salt",
    same_site: "Lax"
  )

  plug(Samen.WebTest.AccountFooterSubsetRouter)
end

defmodule Samen.WebTest.PrefixRootController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  def index(conn, _params),
    do:
      Samen.Web.Home.RootPage.render(conn,
        name: "Prefixed App",
        namespace: Samen.WebTest.Operator,
        repo: Samen.WebTest.Repo,
        home_path: "/app/home",
        login_path: "/app/login",
        signup_path: "/app/signup"
      )
end

defmodule Samen.WebTest.AccountFooterPrefixRouter do
  @moduledoc """
  An app whose surfaces live under `/app/...` (and whose sign-out is `/app/out`): the navigation, the home page and the
  sign-out form must name those paths, on a host that is not laid out like the defaults.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @current_org_labels %{
    otp_app: Samen.WebTest.SecurityHost.otp_app(),
    authn: {:app_env, Samen.WebTest.SecurityHost.otp_app(), :auth_required?},
    identity_namespace: Samen.WebTest.Operator
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser)

    get("/", Samen.WebTest.PrefixRootController, :index)

    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      signup_path: "/app/signup",
      verify_path: "/app/verify",
      reset_path: "/app/reset",
      login_path: "/app/login",
      logout_path: "/app/out",
      invite_path: "/app/invite",
      totp_path: "/app/2fa",
      labels: %{tenant_landing: "/app/home", otp_app: Samen.WebTest.SecurityHost.otp_app()}
    )

    samen_onboarding_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, path: "/app/onboarding", labels: @current_org_labels)
    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, path: "/app/home", labels: @current_org_labels)
    samen_module_routes(:billing, Samen.WebTest.Billing, repo: Samen.WebTest.Repo, path: "/app/billing", labels: @current_org_labels)
    samen_notifications_routes(:notifications, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, path: "/app/inbox", labels: @current_org_labels)
  end
end

defmodule Samen.WebTest.AccountFooterPrefixEndpoint do
  @moduledoc "The endpoint of `Samen.WebTest.AccountFooterPrefixRouter`. `server: false`."
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)

  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])

  plug(Plug.Session,
    store: :cookie,
    key: "_samen_web_account_footer_prefix_test",
    signing_salt: "account-footer-prefix-salt",
    same_site: "Lax"
  )

  plug(Samen.WebTest.AccountFooterPrefixRouter)
end

defmodule Samen.WebTest.BareRouter do
  @moduledoc "A router with one plain route: no surface, no session routes (the route table's \"nothing mounted\" case)."
  use Phoenix.Router
  get("/x", Samen.WebTest.HomeRootController, :index)
end
