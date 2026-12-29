defmodule Samen.WebTest.SecurityHost do
  @moduledoc """
  The test-support HOST seams for the B-SEC LiveView-driving red-path suite
  (`tenant_authz_live_test.exs`).

  ## Why this exists (the S5 coverage gap this closes)

  Every phase-1 tenant-authn proof — `Samen.Web.TenantAuthnCoverageTest`,
  `PawChart.TenantAuthnProdPathTest`, `Driftwood.AuthProdPathTest` — asserted the property
  against `Samen.Web.CurrentOrg.resolve/3` as a UNIT FUNCTION. **No test in the repo drove a
  tenant LiveView through the real router/endpoint**, so the class stayed open one callback
  later (`handle_params/3` on the dead render) behind a green gate. This module + the endpoint
  below are the missing harness: a REAL compiled `Phoenix.Endpoint` + router mounting the REAL
  framework tenant macros, so `Phoenix.LiveViewTest.live/2` and a plain dead-render
  `Phoenix.ConnTest.get/2` can reproduce the confirmed attacks end-to-end.

  The host is a FICTIONAL app (`:samen_web_security_test_host`) whose `:auth_required?` flag the
  suite arms/disarms in isolation — never poisoning `:samen_web` for other suites.
  """

  @otp_app :samen_web_security_test_host

  @doc "The fictional host otp_app whose `:auth_required?` flag the suite arms/disarms."
  def otp_app, do: @otp_app

  @doc "Arm the host (prod posture — the tenant gate engages)."
  def arm!, do: Application.put_env(@otp_app, :auth_required?, true)

  @doc "Disarm the host (the sanctioned dev/dogfood posture)."
  def disarm!, do: Application.put_env(@otp_app, :auth_required?, false)

  @doc """
  The `:authorized_orgs` membership seam — the BYO-auth shape `Samen.Web.CurrentOrg` calls with
  the authenticated principal id appended. Backed by app env so a test can grant a principal
  membership in exactly the orgs it means to.
  """
  def authorized_org_ids(user_id),
    do: Application.get_env(:samen_web, :security_test_authorized_orgs, %{})[user_id] || []

  @doc "Grant `user_id` membership in `org_ids` for the duration of a test."
  def grant!(user_id, org_ids) do
    current = Application.get_env(:samen_web, :security_test_authorized_orgs, %{})
    Application.put_env(:samen_web, :security_test_authorized_orgs, Map.put(current, user_id, org_ids))
  end

  @doc "Clear every granted membership."
  def revoke_all!, do: Application.put_env(:samen_web, :security_test_authorized_orgs, %{})
end

defmodule Samen.WebTest.SecurityRouter do
  @moduledoc """
  A REAL router mounting the REAL framework tenant route macros over the samen_web test host's
  materialized scopes, driftwood-shaped (the `:authn` + `:authorized_orgs` seams present).

  Mounted through the macros — NOT hand-written `live/3` routes — so whatever `on_mount` the
  macro emits is what this suite exercises. If someone removes
  `{Samen.Web.TenantAuthz, :require_tenant}` from a macro, the red paths here go green-for-the-
  attacker and the suite fails.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @labels %{
    otp_app: :samen_web_security_test_host,
    title: "Security Probe",
    authn: {:app_env, :samen_web_security_test_host, :auth_required?},
    authorized_orgs: {Samen.WebTest.SecurityHost, :authorized_org_ids, []}
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(Samen.Web.Language, namespace: Samen.WebTest.Operator)
  end

  # The record screen rides the CSRF-protected pipeline a generated host's `:browser` carries (the others here do not).
  pipeline :browser_csrf do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(Samen.Web.Language, namespace: Samen.WebTest.Operator)
    plug(:fetch_flash)
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser_csrf)

    # ADR-056 - the generic record screen over `Records.Item`: the shape of a generated app's `Vertical.Record` (an
    # organisation policy on every action, no role rule, archivable, one vault field, `keyset_sort: :inserted_at`).
    # What refuses a viewer there is the screen's own role gate.
    samen_records_routes(:records, Samen.WebTest.Records,
      resource: Samen.WebTest.Records.Item,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # A resource whose policy lets reads through: only the screen's own organisation filter holds the boundary.
    samen_records_routes(:records, Samen.WebTest.Records,
      resource: Samen.WebTest.Records.Loose,
      repo: Samen.WebTest.Repo,
      path: "/loose-records",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # Mounts the screen must refuse to serve (each is a resource of its mounted domain). `Open` has an authorizer, the
    # `org_id` column and the `inserted_at` keyset sort and nothing else, so it isolates the organisation-policy rule;
    # `RichTypes.Item` has no authorizer and no keyset sort, so more than one rule refuses it; `ModelCall` is
    # framework-internal; `Docs.Note` is organisation-scoped without the `inserted_at` keyset sort.
    samen_records_routes(:records, Samen.WebTest.Records,
      resource: Samen.WebTest.Records.Open,
      repo: Samen.WebTest.Repo,
      path: "/open-records",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    samen_records_routes(:records, Samen.WebTest.RichTypes,
      resource: Samen.WebTest.RichTypes.Item,
      repo: Samen.WebTest.Repo,
      path: "/no-policy-records",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    samen_records_routes(:records, Samen.AI.Domain,
      resource: Samen.AI.ModelCall,
      repo: Samen.WebTest.Repo,
      path: "/internal-records",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    samen_records_routes(:records, Samen.Scopes.Docs,
      resource: Samen.Scopes.Docs.Note,
      repo: Samen.WebTest.Repo,
      path: "/unsorted-records",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )
  end

  scope "/" do
    pipe_through(:browser_csrf)

    # The settings surface behind the CSRF-protected pipeline a generated host's `:browser` carries, and the same surface
    # on the operator plane (`reveal_decision_test.exs` posts reveal decisions to both).
    samen_settings_routes(:settings, Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      path: "/protected-settings",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator),
      spine_sessions: true,
      spine_totp: true
    )

    # What an organisation pays the app's own company, where the settings lead to when an account is deleted.
    samen_plan_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: Map.merge(@labels, %{identity_namespace: Samen.WebTest.Operator, operator_org_id: "0f000000-0000-4000-8000-0000000000ad"})
    )

    samen_settings_routes(:settings, Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      path: "/operator-settings",
      plane: :operator,
      operator_id: "op-settings",
      target_org_id: "0b7a1c52-6f0e-4c1f-9d0a-51f1c2f6a001",
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator),
      spine_sessions: true
    )
  end

  scope "/" do
    pipe_through(:browser)

    # `:identity_namespace` wired like a real host (driftwood's router), so a REAL spine login
    # resolves a principal + its membership role on the CRM mount (`tenant_role_surfaces_test.exs`).
    samen_module_routes(:crm, Samen.Scopes.Crm,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The leads lens reads the CRM Person through the derived CRM mount (`:crm_namespace`).
    samen_module_routes(:marketing, Samen.Scopes.Marketing,
      repo: Samen.WebTest.Repo,
      labels: @labels |> Map.put(:identity_namespace, Samen.WebTest.Operator) |> Map.put(:crm_namespace, Samen.Scopes.Crm)
    )

    samen_settings_routes(:settings, Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: @labels,
      spine_totp: true
    )

    # ADR-045 §4.4 (S1a) — a tenant MODULE surface (flags) with the `:identity_namespace` seam
    # wired to the Operator/Identity namespace, so an armed host derives the acting principal's
    # REAL `Identity.Membership` role for its admin-gated `write_scope` (a member's flag toggle is
    # refused; an admin's succeeds — driven end-to-end in `tenant_authz_live_test.exs`).
    samen_flags_routes(:flags, Samen.WebTest.Primitives,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # ADR-047 A6 (the A5 verifier's third "could not prove here"): the AI kit — and with it
    # the A5 AGENT surfaces `/ai/agents` + `/ai/agents/:id` — was mounted by no router this
    # LiveView-DRIVING harness covers, so the tenant authn gate on those two routes was only
    # ever verified structurally. Mounting the macro here puts them under the same armed
    # dead-render red paths every other tenant surface rides. Cheap, and it closes the gap.
    samen_ai_routes(:ai, Samen.Scopes.Crm,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # P17 (ADR-045 §3, P17-carry-2) — the TENANT own-org analytics surface. It was mounted by
    # NO router this LiveView-DRIVING harness covers, so the on_mount tenant gate + CurrentOrg
    # org-authority pinning on `/analytics` were only ever verified by-construction (the read
    # layer was proven in `tenant_analytics_test.exs`, never end-to-end through a real mount).
    # Mounting the macro here puts `/analytics` under the SAME armed `?org=`-forge red paths every
    # other tenant surface rides: an authenticated member of org A asking for org B is bound to A,
    # never B (org bound from the authenticated scope, forge refused). Driven in
    # `tenant_analytics_route_e2e_test.exs`.
    samen_tenant_analytics_routes(Samen.Scopes.Crm,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The ⌘K search page, with the `:identity_namespace` seam so a real login resolves the person's membership role
    # (`tenant_role_reads_test.exs`).
    samen_search_routes(:search, Samen.WebTest.Primitives,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The framework session spine's `POST /login` (what writes `samen_session_token`) and the tenant
    # notifications inbox + preferences, so a REAL login can be followed by a REAL inbox render
    # (`notifications_spine_session_test.exs`).
    samen_auth_routes(namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo)

    # The plain-controller routes the files and CSV macros emit (`/files/:id/bytes`,
    # `/csv/export/:resource`): mounted so a REAL router carries the mount to the controllers
    # (`files_csv_router_test.exs`), the way a host's router does.
    samen_files_routes(:files, Samen.WebTest.Primitives,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The Work module surfaces (tasks, task detail, projects, timeline, tree) with the `:identity_namespace` seam, so
    # a real login resolves the signed-in person's membership role on them (`tenant_role_crm_work_test.exs`).
    samen_module_routes(:work, Samen.Scopes.Work,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The Support, Billing and (above) Marketing surfaces with the `:identity_namespace` seam, so a real login resolves
    # the signed-in person's membership role on them (`tenant_role_support_billing_marketing_test.exs`); Support carries
    # the CMS namespace as its knowledge base.
    samen_module_routes(:support, Samen.WebTest.Support,
      repo: Samen.WebTest.Repo,
      labels: @labels |> Map.put(:identity_namespace, Samen.WebTest.Operator) |> Map.put(:kb_namespace, Samen.Scopes.Cms)
    )

    samen_module_routes(:billing, Samen.WebTest.Billing,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    samen_csv_routes(:csv, Samen.Scopes.Crm,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    samen_notifications_routes(:notifications, Samen.WebTest.Primitives,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The automation builder, with the `:identity_namespace` seam (`tenant_role_automation_test.exs`).
    samen_automation_routes(:automation, Samen.WebTest.Automation,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The onboarding wizard over the Identity namespace (`tenant_role_settings_test.exs`).
    samen_onboarding_routes(Samen.WebTest.Operator,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )

    # The chat inbox and room, with the `:identity_namespace` seam, so a real login resolves the signed-in person's
    # membership role on them (`tenant_role_chat_test.exs`).
    samen_chat_routes(:chat, Samen.Scopes.Chat,
      repo: Samen.WebTest.Repo,
      labels: Map.put(@labels, :identity_namespace, Samen.WebTest.Operator)
    )
  end
end

defmodule Samen.WebTest.SecurityErrorHTML do
  @moduledoc false
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule Samen.WebTest.SecurityEndpoint do
  @moduledoc """
  A minimal `Phoenix.Endpoint` for the B-SEC red-path suite.
  `server: false`: it is driven entirely by `Phoenix.ConnTest` / `Phoenix.LiveViewTest`, never a
  listening socket.
  """
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)

  # REQUIRED for the red paths to be non-vacuous: `Plug.Parsers` is what calls
  # `Plug.Conn.fetch_query_params/1`, so without it a `?org=<victim>` never reaches the
  # LiveView's `params` at all and every attack would "pass" for the wrong reason.
  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])

  plug(Plug.Session,
    store: :cookie,
    key: "_samen_web_security_test",
    signing_salt: "sec-probe-salt",
    same_site: "Lax"
  )

  plug(Samen.WebTest.SecurityRouter)
end
