defmodule Samen.WebTest.AccountFooterRouter do
  @moduledoc """
  A REAL router for the account-footer and dead-link proofs (`account_footer_test.exs`, `no_dead_links_test.exs`): the
  framework sign-in routes, the setup wizard, the home page and every tenant module surface a generated app can mount,
  each through its route macro and over the host's CSRF pipeline (`protect_from_forgery`, as a generated router has),
  so a sign-out form's token is checked for real.

  Two mount sets share the router so the proofs can tell a mounted surface from a missing one: the full set at the
  root, and nothing else. `@current_org_labels` here carries no `:surfaces` (a full vertical: every group is mounted);
  `Samen.WebTest.AccountFooterSubsetRouter` carries the list a generated app's router carries.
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

    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: %{tenant_landing: "/home", otp_app: Samen.WebTest.SecurityHost.otp_app()}
    )

    samen_onboarding_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    samen_module_routes(:crm, Samen.WebTest.Crm, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_module_routes(:billing, Samen.WebTest.Billing, repo: Samen.WebTest.Repo, labels: @current_org_labels)

    samen_module_routes(:support, Samen.WebTest.Support,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@current_org_labels, :kb_namespace, Samen.WebTest.Cms)
    )

    samen_module_routes(:marketing, Samen.WebTest.Marketing,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@current_org_labels, :crm_namespace, Samen.WebTest.Crm)
    )

    samen_module_routes(:work, Samen.WebTest.Work, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_notifications_routes(:notifications, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_files_routes(:files, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_flags_routes(:flags, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_search_routes(:search, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_automation_routes(:automation, Samen.WebTest.Automation, repo: Samen.WebTest.Repo, labels: @current_org_labels)
    samen_settings_routes(:settings, Samen.WebTest.Operator, repo: Samen.WebTest.Repo, labels: @current_org_labels, spine_totp: true)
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
  The router of an app that mounts a SUBSET, labelled the way a generated app's router labels it
  (`surfaces: [:inbox, :billing]`): billing and the inbox are mounted, CRM, support, marketing, automation and search
  are not. Its sidebars must name only what is mounted.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @current_org_labels %{
    otp_app: Samen.WebTest.SecurityHost.otp_app(),
    authn: {:app_env, Samen.WebTest.SecurityHost.otp_app(), :auth_required?},
    identity_namespace: Samen.WebTest.Operator,
    surfaces: [:inbox, :billing]
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser)

    samen_auth_routes(
      namespace: Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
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
