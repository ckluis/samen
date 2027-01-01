defmodule Samen.Web.Router do
  @moduledoc """
  The router macro a host uses to mount a `samen_web` module's LiveView pages in ~5 lines
  (ADR-009 §3.4).

  `samen_module_routes/3` builds a `Samen.Web.Mount` from the host's `namespace` + `repo`
  + `domain` (three facts; the struct derives resource modules), threads it through a
  `live_session` session, and declares the module's routes. The mount travels in the signed
  session so it is present on both the initial dead render and the websocket reconnect
  (ADR-009 §3.5).

  ## Usage

  The macro expands into `live_session` + `live` declarations, so the host router must have
  `Phoenix.LiveView.Router` imported — which a Phoenix app's `use MyAppWeb, :router` already
  provides (a bare `use Phoenix.Router` needs an explicit `import Phoenix.LiveView.Router`).

      import Samen.Web.Router

      scope "/", DriftwoodWeb do
        pipe_through :browser

        samen_module_routes :crm,     Driftwood.Crm,     repo: Driftwood.Repo
        samen_module_routes :billing, Driftwood.Billing, repo: Driftwood.Repo
        samen_module_routes :support, Driftwood.Support, repo: Driftwood.Repo
      end

  Three lines mount all inherited pages. `plane:` defaults `:tenant`; an operator surface
  passes `plane: :operator` (with `operator_id:` / `target_org_id:`).

  ## Options

    * `:repo`   — REQUIRED. The host's Ecto repo (PiiResolution needs it).
    * `:domain` — the host Ash domain (default: `namespace`).
    * `:plane`  — `:tenant` (default) or `:operator`. The public kinds `:kb` and `:csat` have no operator plane.
    * `:operator_id` / `:target_org_id` — for the operator plane.
    * `:path`   — the mount path prefix (default `/crm`, `/billing`, `/support`).
    * `:labels` — optional UI copy overrides (workspace title, glyph, crumb root).
    * `:session_name` — override the `live_session` name (default derived from kind+path).
  """

  @doc "Mount a samen_web module (`:crm | :billing | :support | :marketing`) under the host router scope."
  defmacro samen_module_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, default_path(kind))
    session_name = Keyword.get(opts, :session_name, session_name(kind, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      Samen.Web.Router.__refuse_public_on_operator__!(kind, opts)

      # Build the mount at compile-of-the-router time, serialize to a session-safe map.
      # This runs in the host router module context, so `namespace`/`repo` are resolved.
      mount =
        Samen.Web.Mount.new(
          kind,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(kind, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the OPERATOR / SaaS-company control-plane workspace in ONE line (ADR-010 §7.2).

  `namespace` is the host's OPERATOR namespace (a domain that mounted Identity + Billing +
  Support blueprints — e.g. `Driftwood.Operator`). The macro builds ONE operator-plane mount
  (`scope_kind: :operator`) carrying the operator org id in its labels, threads it through a
  `live_session`, and declares all operator routes (Accounts · Platform billing · Revenue ·
  Desk) — a WS-B surface added here (e.g. Revenue, B3) is inherited by every vertical that
  already calls the macro at 0 new LiveView lines (AC-X1).

      import Samen.Web.Router

      scope "/" do
        pipe_through :browser
        samen_operator_routes Driftwood.Operator,
          repo: Driftwood.Repo,
          labels: %{operator_authority: {MyApp.Auth, :operator_role, []}}
      end

  ## Operator-ROLE authorization (T146 — fail CLOSED, by construction)

  Every route this macro declares mounts through an `on_mount`
  (`{Samen.Web.Operator.Authz, :require_operator}`) that derives operator authority from the
  AUTHENTICATED SESSION PRINCIPAL — via the host's `:operator_authority` seam (below) — and
  FAILS CLOSED (redirect to `/login`, renders nothing) for any principal that is NOT an operator.
  A plain authenticated TENANT user therefore cannot reach `/operator/*`. The authority is NEVER
  fabricated from the mount. A host that wires no `:operator_authority` gets NO operator access
  (deny-by-default). See `Samen.Web.Operator.Authz`.

  ## The operator seat's PII plane is `:tenant` of the operator org, NOT `:operator`

  ADR-010 §7.2 (load-bearing): the operator's OWN workspace reads the operator org over its OWN
  book of business on the TENANT plane (clear). The word "operator" names the ORG/WORKSPACE; the
  PII plane is `:tenant`. Only the drill-into-a-tenant action ("Open account") uses
  `plane: :operator` (masked), via the existing `samen_module_routes ... plane: :operator`.

  ## Options

    * `:repo`            — REQUIRED. The host's Ecto repo.
    * `:domain`          — the host Ash domain (default: `namespace`).
    * `:operator_org_id` — the well-known operator org id (else resolved via app env or the
      single seeded Org row — see `Samen.Web.Operator.org_id/1`).
    * `:operator_authority` — the operator-ROLE seam (T146): an `{mod, fun, args}` MFA called
      with the authenticated principal id APPENDED, returning an operator role
      (`Samen.OperatorPlane.Actor.roles/0`) or `nil`. ABSENT → deny-by-default (no operator
      access). See `Samen.Web.Operator.Authz`; a dev-only default is
      `{Samen.Web.Operator.Authz, :dev_operator_role, [otp_app]}`.
    * `:login_path` — where a non-operator principal is redirected (default `"/login"`).
    * `:path`            — the mount path prefix (default `/operator`).
    * `:labels`          — optional UI copy overrides (operator workspace title/glyph, etc.).
    * `:include_aggregate` — also mount the `aggregate` page on THIS operator mount (default
      `false`). A host that already wires its own token-blind aggregate (a vertical-shaped
      projection via `aggregate_loader:`) mounts it separately and leaves this `false`, so the
      route is not declared twice.
    * `:fleet_cockpit` — mount the WS-J fleet cockpit (ADR-044 §5/§7/§9, T84b) on THIS operator
      mount (default `false`): `/fleet` (tier-1 platform aggregates + the merged T156 cross-
      tenant health surfaces), `/fleet/:app_id` (tier-2 cohort rows), `/fleet/directives` (J4
      flag/announcement publish), `/fleet/register` (J1 register/enroll). Rides the SAME
      `live_session` as every other operator route, so it inherits the T146 `:require_operator`
      `on_mount` gate (RP-J-12) — there is no separate fleet auth hook to forget. A further
      `roles[:fleet]` check (ADR-044 §6.3, the J3 args-carrier) runs INSIDE each fleet LiveView's
      own `mount/3` (role-gated, not session-gated — §5.4's tier-1/2 ladder).
    * `:fleet_namespace` — the `Samen.Fleet.Scope`-mounted Ash domain the cockpit reads
      (`Samen.Fleet.read/2`'s `namespace:` opt) — required when `:fleet_cockpit` is `true` and
      the host's `:fleet` mode is `:manual`/`:heartbeat`; irrelevant (and harmless) for the
      zero-config `:embedded` default (§8.1).
    * `:records` — `[domain: MyApp.Vertical, resource: MyApp.Vertical.Record]`: mount the masked, read-only drill-in into
      one organisation's records, `/records/:org_id` (`Samen.Web.Operator.RecordsLive`, ADR-056 D4), over the same resource
      `samen_records_routes/3` serves to the tenant. Absent, the route does not exist. The resource is named here and never
      by a request; both keys are required (the router does not compile with one).
    * `:session_name`    — override the `live_session` name (default `:samen_operator`).

  ## The tier-2 deep-link RESOLVE routes (always mounted, ADR-044 §5.3)

  `GET #{"{path}"}/deliverability/resolve`, `.../automation/resolve`, `.../activity/resolve` —
  the handle→org_id lookup a cockpit's tier-2 deep link lands on — are mounted UNCONDITIONALLY
  (not gated by `:fleet_cockpit`), because ANY product with the drill-in family already mounted
  can be a resolve TARGET regardless of whether it also hosts a cockpit. Handle resolution is
  NOT tier-3 access (§16.4a) — it runs behind the SAME T146 `on_mount` this macro always
  attaches, then redirects to the canonical `:org_id` drill-in, which composes the FULL
  T146+scope+T150 gate exactly as it does for any other arrival (`Samen.Web.Operator.
  Impersonation.gate_socket/3`, wired by T84a).
  """
  defmacro samen_operator_routes(namespace, opts \\ []) do
    path = Keyword.get(opts, :path, "/operator")
    session_name = Keyword.get(opts, :session_name, :samen_operator)
    include_aggregate = Keyword.get(opts, :include_aggregate, false)
    fleet_cockpit = Keyword.get(opts, :fleet_cockpit, false)
    fleet_namespace = Keyword.get(opts, :fleet_namespace)

    quote bind_quoted: [
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name,
            include_aggregate: include_aggregate,
            fleet_cockpit: fleet_cockpit,
            fleet_namespace: fleet_namespace
          ] do
      operator_labels =
        (Keyword.get(opts, :labels) || %{})
        |> Samen.Web.Router.__operator_labels__(Keyword.get(opts, :operator_org_id))
        |> Samen.Web.Router.__fleet_namespace_label__(fleet_namespace)
        |> Samen.Web.Router.__fleet_cockpit_label__(fleet_cockpit)
        |> Samen.Web.Router.__records_labels__(Keyword.get(opts, :records))
        |> Map.put_new(:operator_path, path)

      mount =
        Samen.Web.Mount.new(
          :operator,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          # The operator seat is the operator org over its OWN book of business — TENANT plane
          # (clear). Crossing to a tenant's masked world is the explicit impersonation link.
          plane: Samen.Web.Plane.tenant(),
          labels: operator_labels
        )

      # T146 — the operator-ROLE authorization hook. Every operator route mounts through this
      # `on_mount`, which derives operator authority from the AUTHENTICATED SESSION PRINCIPAL via
      # the host `:operator_authority` seam and FAILS CLOSED (redirect to /login, renders nothing)
      # for any principal that is not an operator. A plain tenant-user session cannot reach ANY
      # `/operator/*` surface. See `Samen.Web.Operator.Authz`.
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.Operator.Authz, :require_operator}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        live("#{path}/accounts", Samen.Web.Operator.AccountsLive)
        # The B4 health drill-down (ADR-019 / AC-G17-4) — inherited at 0 vertical LOC.
        live("#{path}/accounts/:id", Samen.Web.Operator.AccountDetailLive)
        live("#{path}/accounts/:id/actions", Samen.Web.Operator.AccountActionsLive)
        live("#{path}/billing", Samen.Web.Operator.PlatformBillingLive)
        live("#{path}/revenue", Samen.Web.Operator.RevenueLive)
        # The B6 platform flag admin (ADR-020 / AC-G6-7) — kill switch + ramp +
        # targeting + per-org state; inherited at 0 vertical LOC. Wire the host's
        # Primitives namespace via a `flags_namespace:` label to activate.
        live("#{path}/flags", Samen.Web.Operator.FlagAdminLive)
        # The B8 product-analytics SEED read (ADR-021 / AC-G12-6) — the one funnel +
        # 4-week retention curve over the paf rollup, cross-tenant under the k-anon
        # floor; inherited at 0 vertical LOC.
        live("#{path}/analytics", Samen.Web.Operator.AnalyticsLive)
        live("#{path}/desk", Samen.Web.Operator.DeskLive)
        # T149 B1 — the ticket DETAIL + conversation + reply surface (the missing "resolve a
        # ticket" affordance; DeskLive was list+create+delete only). Rides the SAME operator
        # live_session, so the `{Samen.Web.Operator.Authz, :require_operator}` on_mount gates it
        # (a tenant-user session can never reach it). Reads the operator org's OWN desk on the
        # TENANT plane (the SaaS's own book of business — NOT a per-tenant impersonation drill-in,
        # so not T150-session-gated); a reply posts through the governed `Support.Message` create.
        live("#{path}/desk/:id", Samen.Web.Operator.DeskDetailLive)
        # The B9 webhook DLQ (ADR-038 §5.5) — failed/unprocessable ingress envelopes,
        # listed TOKEN-BLIND (provider · kind · event id · timestamps · attempt count ·
        # error summary + the already-redacted payload; no PII, no vault tokens). Replay
        # + resolve operator actions. Inherited at 0 vertical LOC.
        live("#{path}/webhooks", Samen.Web.Operator.WebhookDlqLive)
        # The E8 automation observability surface (ADR-039 §8.3/§8.4; T42) —
        # run log + per-workflow health aggregates + the operator kill-switch,
        # scoped to ONE tenant org at a time (the route param), reached from
        # the account drill-down's "Automation health →" link. Inherited at
        # 0 vertical LOC; token-blind by construction (no PII column exists on
        # either resource it reads).
        #
        # The ADR-044 §5.3 tier-2 deep-link RESOLVE route (T84b) — a STATIC segment that
        # MUST be declared BEFORE its sibling dynamic `:org_id` route: Phoenix's router
        # dispatches in DECLARATION ORDER, so a dynamic segment declared first would
        # capture "resolve" as `org_id` and this literal route would never be reached.
        # Handle resolution is NOT tier-3 access (§16.4a) — it redirects to the canonical
        # `:org_id` route right below, which is where the full T146+scope+T150 gate
        # actually runs (unchanged, T84a-wired).
        live("#{path}/automation/resolve", Samen.Web.Operator.FleetResolveLive, :automation)
        live("#{path}/automation/:org_id", Samen.Web.Operator.AutomationHealthLive)
        # ADR-047 A5 — the agent oversight surface (per-definition health, the bounded
        # run + turn log, and the DURABLE per-{org, definition} kill switch that replaced
        # A2/A3's host-wide rate trip), scoped to ONE tenant org at a time (the route
        # param), the AutomationHealthLive mirror. Rides this SAME live_session, so the
        # `{Samen.Web.Operator.Authz, :require_operator}` on_mount gates it by
        # construction. The tenant's TRANSCRIPT is never projected to this plane
        # (ADR-047 §7.3 mask-by-omission). Inherited at 0 vertical LOC.
        live("#{path}/agents/:org_id", Samen.Web.Operator.AgentHealthLive)
        # The R2/T114 per-tenant deliverability drill-down (dogfood-report.md R3 —
        # P4's "why didn't this tenant get their email?" job-test) — the T28/T30
        # delivery/suppression store, scoped to ONE tenant org at a time (the
        # route param), reached from the account drill-down's "Deliverability →"
        # link and from the webhook DLQ's org column. Inherited at 0 vertical LOC.
        # (Resolve route declared first — see the automation family's comment above.)
        live("#{path}/deliverability/resolve", Samen.Web.Operator.FleetResolveLive, :deliverability)
        live("#{path}/deliverability/:org_id", Samen.Web.Operator.DeliverabilityLive)
        # The R3/T115 operator activity/audit feed (dogfood-report.md R4 — P4's
        # "what changed in org X in the last 24h?" job-test) — the aud_chain
        # governance tier (incl. T38's impersonation-write rows) merged with
        # T119's versioned change-log, scoped to ONE tenant org at a time (the
        # route param), reached from the account drill-down's "Activity →"
        # link. Inherited at 0 vertical LOC. (Resolve route declared first — see above.)
        live("#{path}/activity/resolve", Samen.Web.Operator.FleetResolveLive, :activity)
        live("#{path}/activity/:org_id", Samen.Web.Operator.ActivityLive)
        # ADR-052 P3 — session REPLAY on the operator plane: the list + the player, scoped to ONE
        # tenant org at a time (the route param). Watching is impersonating: both gate on an
        # ACTIVE impersonation session for the org (`Samen.Web.Replay.Access`, re-checked per
        # frame batch) and resolve every referenced field on the operator plane (`••••` unless a
        # reveal grant covers the subject). Rides this SAME live_session, so the T146
        # `:require_operator` on_mount gates it. Inherited at 0 vertical LOC.
        live("#{path}/replays/:org_id", Samen.Web.Replay.IndexLive)
        live("#{path}/replays/:org_id/:id", Samen.Web.Replay.PlayerLive)
        # ADR-056 D4 — one organisation's records, masked and read-only, inside an ACTIVE impersonation session for it (asked
        # again by every read). Declared only for a host that names the resource (`records:`). Inherited at 0 vertical LOC.
        if Keyword.get(opts, :records) do
          live("#{path}/records/:org_id", Samen.Web.Operator.RecordsLive)
        end

        # Issue #97 — the DATA MAP: the host's ERD + architectural separation (app scopes ·
        # framework substrate · token-blind aggregate plane), generated from the catalog
        # (`Samen.DataMap`). Metadata only — no row is read for any org, so there is nothing
        # to mask. Rides this SAME live_session (`:require_operator`). Inherited at 0 vertical LOC.
        live("#{path}/data-map", Samen.Web.Operator.DataMapLive)
        live("#{path}/feedback", Samen.Web.Operator.FeedbackLive)
        live("#{path}/data-map/:domain", Samen.Web.Operator.DataMapLive)

        if include_aggregate do
          live("#{path}/aggregate", Samen.Web.Operator.AggregateLive)
        end

        # WS-J fleet cockpit (ADR-044 §5/§7/§9, T84b) — opt-in via `fleet_cockpit: true`.
        # Rides this SAME live_session, so RP-J-12 ("no un-gated path") is a property of
        # the macro itself: every route declared here, cockpit or not, carries the
        # `:require_operator` on_mount — there is no separate branch that could omit it.
        if fleet_cockpit do
          live("#{path}/fleet", Samen.Web.Operator.FleetLive)
          live("#{path}/fleet/directives", Samen.Web.Operator.FleetDirectivesLive)
          live("#{path}/fleet/register", Samen.Web.Operator.FleetRegisterLive)
          live("#{path}/fleet/:app_id", Samen.Web.Operator.FleetDetailLive)
        end
      end

      # The no-JavaScript door of "New account" (a form on the accounts page): the same operator authority, derived
      # from the session by the action itself. See `Samen.Web.Operator.AccountController`.
      post("#{path}/accounts", Samen.Web.Operator.AccountController, :create, private: %{samen_mount: mount})
      post("#{path}/accounts/:id/owner", Samen.Web.Operator.AccountController, :invite_owner, private: %{samen_mount: mount})
      post("#{path}/feedback/:id", Samen.Web.Operator.FeedbackController, :status, private: %{samen_mount: mount})
      post("#{path}/feedback/:id/ask", Samen.Web.Operator.FeedbackController, :ask, private: %{samen_mount: mount})
      post("#{path}/accounts/:id/actions/:what", Samen.Web.Operator.AccountActionsController, :run, private: %{samen_mount: mount})

      # The no-JavaScript doors of the record screen (ADR-056 D4): open an audited session with a reason, and ask for one
      # record's protected fields. Declared with the screen. See `Samen.Web.Operator.RecordsController`.
      if Keyword.get(opts, :records) do
        post("#{path}/impersonation/:org_id", Samen.Web.Operator.RecordsController, :open_session, private: %{samen_mount: mount})
        post("#{path}/records/:org_id/reveal", Samen.Web.Operator.RecordsController, :request_reveal, private: %{samen_mount: mount})
      end
    end
  end

  @doc """
  Mount the SHARED webhook ingress (ADR-038 §5.1; B9) — `POST /webhooks/:provider` — in
  ONE line. Vendor-generic: the provider module + config are resolved from HOST config
  at runtime (`config :samen_web, Samen.Web.Webhook, providers: %{...}, repo: ...`), so
  the route stays vendor-free (INV-4). Billing (Stripe) and delivery (ESP) webhooks share
  this one endpoint.

      import Samen.Web.Router

      scope "/" do
        pipe_through :webhook_ingress   # a pipeline running Plug.Parsers with the
                                        # Samen.Web.Webhook.RawBodyReader body reader
        samen_webhook_routes()
      end

  ## One-time host endpoint add (raw-body capture)

  Signature verification needs the exact signed bytes, so the endpoint MUST cache the
  raw body BEFORE `Plug.Parsers` decodes it:

      plug Plug.Parsers,
        parsers: [:urlencoded, :json],
        body_reader: {Samen.Web.Webhook.RawBodyReader, :read_body, []},
        json_decoder: Jason

  ## Options

    * `:path` — the ingress path prefix (default `/webhooks`).
  """
  defmacro samen_webhook_routes(opts \\ []) do
    path = Keyword.get(opts, :path, "/webhooks")

    quote bind_quoted: [path: path] do
      post("#{path}/:provider", Samen.Web.Webhook.IngressController, :create)
    end
  end

  @doc """
  Mount the **reporting side** of the fleet (ADR-044 §3.2/§4.4a/§9.1, WS-J J1) —
  `GET /fleet/health` + `POST /fleet/directive`. Every product mounts this,
  INCLUDING a fleet cockpit (§9.2: "two lines to report"). ≈0-LOC adoption:

      import Samen.Web.Router

      samen_fleet_routes(otp_app: :my_app)

  The `POST /fleet/directive` receiver needs the exact signed bytes, so the
  host's endpoint must wire the SAME raw-body reader the webhook ingress uses:

      plug Plug.Parsers,
        parsers: [:urlencoded, :json],
        body_reader: {Samen.Web.Webhook.RawBodyReader, :read_body, []},
        json_decoder: Jason

  ## Options

    * `:otp_app` — required. The `Application.get_env(otp_app, ...)`
      namespace `Samen.Fleet.mode/1` and `Samen.Fleet.LocalCredential` read.
    * `:path` — the route path prefix (default `/fleet`).
  """
  defmacro samen_fleet_routes(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    path = Keyword.get(opts, :path, "/fleet")

    quote bind_quoted: [otp_app: otp_app, path: path] do
      fleet_opts = [otp_app: otp_app]

      get("#{path}/health", Samen.Web.FleetController, :health, private: %{samen_fleet: fleet_opts})

      post("#{path}/directive", Samen.Web.FleetController, :directive,
        private: %{samen_fleet: fleet_opts}
      )
    end
  end

  @doc """
  Mount the **cockpit-side ingest** of the fleet (ADR-044 §4.4a, WS-J J1) —
  `POST /fleet/enroll` + `POST /fleet/heartbeat`. Only a fleet COCKPIT mounts
  this (§3.1). ≈0-LOC adoption on whichever product hosts the cockpit:

      import Samen.Web.Router

      samen_fleet_ingest_routes(namespace: MyApp.Fleet)

  `namespace` is a `Samen.Fleet.Scope`-mounted Ash domain (see that module).
  Needs the SAME raw-body reader `samen_fleet_routes/1` documents.

  ## Options

    * `:namespace` — required. The Ash domain `Samen.Fleet.Registry` operates over.
    * `:path` — the route path prefix (default `/fleet`).
  """
  defmacro samen_fleet_ingest_routes(opts) do
    namespace = Keyword.fetch!(opts, :namespace)
    path = Keyword.get(opts, :path, "/fleet")

    quote bind_quoted: [namespace: namespace, path: path] do
      fleet_ingest_opts = [namespace: namespace]

      post("#{path}/enroll", Samen.Web.FleetIngressController, :enroll,
        private: %{samen_fleet_ingest: fleet_ingest_opts}
      )

      post("#{path}/heartbeat", Samen.Web.FleetIngressController, :heartbeat,
        private: %{samen_fleet_ingest: fleet_ingest_opts}
      )
    end
  end

  @doc """
  Mount the **public status page** (T166 / ADR-050, G11) — `GET /status`, the one
  fleet-substrate surface with no authority gate on it. ≈0-LOC adoption on whichever
  product hosts the cockpit, in a PUBLIC router scope (no auth pipeline, no
  `on_mount`) — the same posture as `samen_module_routes :kb` / `:csat`:

      import Samen.Web.Router

      scope "/", MyAppWeb do
        pipe_through :browser
        samen_fleet_status_route(namespace: MyApp.Fleet)
      end

  It renders `Samen.Fleet.PublicStatus.read/2` — the token-blind projection of the
  status the EXISTING probes already computed (mode-A pull / mode-B heartbeat with
  ADR-044 §4.6 dead-man staleness). It re-probes nothing and it publishes nothing
  until an operator opts an app in with
  `Samen.Fleet.Registry.set_publish_status/4` — `flt_app.publish_status` defaults to
  `false`, so mounting this route on a live cockpit exposes an empty page, never the
  fleet.

  Rate-limited per remote IP through the shared `Samen.Web.RateLimit` seam
  (`:public_status_ip`, default 120/min — tune it there, not here). Over the window
  is a bare 429.

  The default path is `/status`, deliberately NOT under `/fleet`: everything under
  `/fleet*` is authority-gated and cross-checked by `mix samen.verify.fleet_wire`
  against `Samen.Fleet.RouteTable.declared/0`, and a public path does not belong in
  that surface.

  ## Options

    * `:namespace` — required. The `Samen.Fleet.Scope`-mounted Ash domain.
    * `:path` — the route path (default `/status`).
    * `:labels` — optional operator-authored chrome (`%{title: "Acme status"}`).
      Operator-authored ONLY: this string is rendered on a public page.
  """
  defmacro samen_fleet_status_route(opts) do
    namespace = Keyword.fetch!(opts, :namespace)
    path = Keyword.get(opts, :path, "/status")
    labels = Keyword.get(opts, :labels, quote(do: %{}))

    quote bind_quoted: [namespace: namespace, path: path, labels: labels] do
      status_opts = [namespace: namespace, labels: labels]

      get(path, Samen.Web.FleetStatusController, :index,
        private: %{samen_fleet_status: status_opts}
      )
    end
  end

  @doc """
  Mount the page that the link to unsubscribe in a marketing email opens (ADR-014 §7): `GET` asks, `POST` unsubscribes.

      scope "/" do
        # no :browser pipeline: a mail program posts here without a session (RFC 8058)
        samen_unsubscribe_routes(MyApp.Marketing)
      end

  Mount it in a scope WITHOUT CSRF protection and without a sign-in. The signed link is the proof, and all it can do is stop emails. Then
  name the path, with the prefix of its scope, so that the emails link to it, and the address of the app:

      config :samen_core, Samen.Marketing.Unsubscribe, paths: %{MyApp.Marketing => "/unsubscribe"}
      config :samen_core, Samen.Delivery.AuthMailer, base_url: "https://app.example.com"

  A campaign does not send without them.

  ## Options

    * `:path`: the path before the link's own part (default `/unsubscribe`).
    * `:labels`: `%{title: "..."}`, the heading of the page.
  """
  defmacro samen_unsubscribe_routes(domain, opts \\ []) do
    quote bind_quoted: [domain: domain, path: Keyword.get(opts, :path, "/unsubscribe"), labels: Keyword.get(opts, :labels, quote(do: %{}))] do
      private = %{samen_unsubscribe: [domain: domain, labels: labels]}

      get(path <> "/:token", Samen.Web.UnsubscribeController, :show, private: private)
      post(path <> "/:token", Samen.Web.UnsubscribeController, :confirm, private: private)
    end
  end

  @doc """
  Mount the FLAGSHIP cross-plane realtime CHAT (ADR-012 §6.3) — the `/chat` inbox + `/chat/:id`
  room — over the resources of `Samen.Scopes.Chat`, or of a mount of the app's own. A tenant chat and a
  SaaS-desk chat are the SAME LiveViews on different planes.

      import Samen.Web.Router

      # TENANT plane — the org's own chat console.
      samen_chat_routes :chat, Samen.Scopes.Chat, repo: Driftwood.Repo

      # SaaS-DESK plane — the operator drills into a tenant's cross-plane threads (masked),
      # reaching them through the impersonation bridge carrying the tenant org_id (§2.3).
      samen_chat_routes :chat, Samen.Scopes.Chat,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/desk-chat"

  ## One-time host supervision-tree add

  The realtime path needs a running `Phoenix.PubSub` (the host's — default `Driftwood.PubSub`,
  overridable via a `:pubsub` label on the mount) and, for who's-online/typing, the framework
  presence server. Add to the host's supervision tree:

      {Phoenix.PubSub, name: Driftwood.PubSub},        # already present in a Phoenix app
      {Samen.Web.Chat.Presence, pubsub_server: Driftwood.PubSub}

  ## Options

    * `:repo`            — REQUIRED. The host's Ecto repo.
    * `:domain`          — the host Ash domain (default: `namespace`).
    * `:plane`           — `:tenant` (default) or `:operator`.
    * `:operator_id` / `:target_org_id` — for the operator-desk plane (§2.3).
    * `:path`            — the mount path prefix (default `/chat`).
    * `:labels`          — optional UI copy overrides + a `:pubsub`/`:presence`/`:object_cards`
      seam (data on the mount).
    * `:session_name`    — override the `live_session` name.
    * `:on_mount`        — OPTIONAL `on_mount` hooks for this chat `live_session` (default `[]`).
      An OPERATOR-plane chat mount (the operator desk-chat) passes
      `[{Samen.Web.Operator.Authz, :require_operator}]` (with an `:operator_authority` label) so
      the operator-ROLE gate runs on the WEBSOCKET mount, not just the HTTP dead-render (T146).
  """
  defmacro samen_chat_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/chat")
    session_name = Keyword.get(opts, :session_name, session_name(:chat, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      mount =
        Samen.Web.Mount.new(
          :chat,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # T146 — an OPTIONAL `:on_mount` (default `[]`, a no-op for every existing caller). A host
      # mounting the chat LiveViews on the OPERATOR plane (`plane: :operator`, e.g. the operator
      # desk-chat) passes `on_mount: [{Samen.Web.Operator.Authz, :require_operator}]` so the
      # operator-ROLE authz gate runs on the WEBSOCKET mount too (the conn pipeline gates only the
      # HTTP dead-render; same-live_session live-nav is gated only by on_mount). Requires an
      # `:operator_authority` label on the mount. Tenant-plane chat passes nothing → unchanged.
      #
      # B-SEC / S1 — the framework TENANT authz gate is APPENDED to whatever the host passes, so
      # chat can never be the one tenant surface that misses it. On an operator-plane chat mount
      # `:require_tenant` is inert (T146/T150 own that plane); on a tenant mount it is the
      # dead-render halt + org-authority pin every other tenant `live_session` carries.
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        # the suite first, so that a page that is off is 404 before a hook of the host redirects to a sign-in
        on_mount: [{Samen.Web.SuiteGate, :chat} | Keyword.get(opts, :on_mount, [])] ++ [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:chat, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the framework NOTIFICATIONS INBOX (WS-A design §2.4; ADR-016 §4) — the
  `/notifications` inbox every vertical inherits — in ONE line, on either plane.

  `namespace` is the app's name for its PRIMITIVES: the domain that `use`d `Samen.Scopes.Primitives`, or, once the
  app lists the framework's own domain, the `adopted_from` of its config (`Samen.Suite`) — it materializes `Notification` + `NotificationPreference`,
  e.g. `Driftwood.Primitives`).

      import Samen.Web.Router

      # TENANT plane — the org's own inbox (rendered_body clear).
      samen_notifications_routes :notifications, Driftwood.Primitives, repo: Driftwood.Repo

      # OPERATOR / impersonation plane — the SAME LiveView, masked (••••), reached
      # through the impersonation bridge carrying the tenant org_id.
      samen_notifications_routes :notifications, Driftwood.Primitives,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/notifications"

  Realtime needs a running `Phoenix.PubSub` (the host's — the mount's `:pubsub` label,
  default `Driftwood.PubSub`) and the kernel engine wired to the web broadcaster:

      config :samen_core, Samen.Notifications.Engine,
        broadcaster: Samen.Web.Notifications.PubSubBroadcaster
      config :samen_web, Samen.Web.Notifications.PubSubBroadcaster, pubsub: MyApp.PubSub

  Options: as `samen_chat_routes/3` (`:repo` required; `:domain`, `:plane`,
  `:operator_id`/`:target_org_id`, `:path` (default `/notifications`), `:labels`,
  `:session_name`).
  """
  defmacro samen_notifications_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/notifications")
    session_name = Keyword.get(opts, :session_name, session_name(:notifications, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :notifications,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:notifications, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the TENANT feature-flag admin (WS-B B6; ADR-020; design G6 §3.5) — the
  `/flags` settings page where a tenant ADMIN toggles/ramps/targets their org's own
  feature flags — in ONE line, on either plane.

  `namespace` is the app's name for its PRIMITIVES: the domain that `use`d `Samen.Scopes.Primitives`, or, once the
  app lists the framework's own domain, the `adopted_from` of its config (`Samen.Suite`) — it materializes `FeatureFlag`, e.g.
  `Driftwood.Primitives`).

      import Samen.Web.Router

      # TENANT plane — the org's own flag settings (admin-gated writes).
      samen_flags_routes :flags, Driftwood.Primitives, repo: Driftwood.Repo

      # OPERATOR / impersonation plane — the SAME LiveView, read-only posture,
      # reached through the impersonation bridge carrying the tenant org_id.
      samen_flags_routes :flags, Driftwood.Primitives,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/tenant-flags"

  Writes are KERNEL-enforced (`OrgScope` + `RoleAtLeast :admin` + the
  `NonPiiTargeting` write refusal); the UI posture is `writable?/1`. Options: as
  `samen_notifications_routes/3` (`:repo` required; `:domain`, `:plane`,
  `:operator_id`/`:target_org_id`, `:path` (default `/flags`), `:labels`,
  `:session_name`).
  """
  defmacro samen_flags_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/flags")
    session_name = Keyword.get(opts, :session_name, session_name(:flags, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :flags,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:flags, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the framework TENANT own-org ANALYTICS surface (P17; ADR-045 §3) — the org-scoped,
  k-anonymity-floored activation view a tenant sees over its OWN org — in ONE line.

      import Samen.Web.Router

      # TENANT plane — the org's own floored analytics (`/analytics`).
      samen_tenant_analytics_routes Driftwood.Primitives, repo: Driftwood.Repo

  This is the SEPARATE org-scoped path (ADR-045 §3), NOT the cross-tenant operator
  analytics (`samen_operator_routes`'s `/operator/analytics`, T144-gated) and NOT a
  relaxation of T144. The single `Samen.Web.Tenant.AnalyticsLive` route rides a tenant
  `live_session` behind `{Samen.Web.TenantAuthz, :require_tenant}` (the same gate every
  tenant surface mounts through) so the org authority is PINNED to the authenticated
  principal — a client `?org=` can only select among that principal's authorized orgs, and
  every read is bound to the caller's OWN org (`Samen.Web.Tenant.AnalyticsReads`). The
  surface is available to the org's admins AND its lower-privilege members (the deliberate
  P17 choice that a `••••`-masked `:member` gets floored insight-without-PII).

  Options: `:repo` (required); `:domain` (default `namespace`), `:plane`, `:path` (default
  `/analytics`), `:labels`, `:session_name`.
  """
  defmacro samen_tenant_analytics_routes(namespace, opts \\ []) do
    path = Keyword.get(opts, :path, "/analytics")
    session_name = Keyword.get(opts, :session_name, session_name(:tenant_analytics, path))

    quote bind_quoted: [
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      mount =
        Samen.Web.Mount.new(
          :analytics,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        live(path, Samen.Web.Tenant.AnalyticsLive)
      end
    end
  end

  @doc """
  Mount the framework FILES surface (WS-E E2.1; ADR-026) — the upload + preview LiveViews
  and the plane-gated `/files/:id` byte-serve route — in ONE line, on either plane.

  `namespace` is the app's name for its PRIMITIVES: the domain that `use`d `Samen.Scopes.Primitives`, or, once the
  app lists the framework's own domain, the `adopted_from` of its config (`Samen.Suite`) — it materializes the `File` resource, e.g.
  `Driftwood.Primitives`).

      import Samen.Web.Router

      # TENANT plane — the org's own file surface (filenames in the clear; bytes serveable).
      samen_files_routes :files, Driftwood.Primitives, repo: Driftwood.Repo

      # OPERATOR / impersonation plane — the SAME LiveViews, filenames masked (••••),
      # byte download refused (no partial-reveal for raw bytes). Reached through the
      # impersonation bridge carrying the tenant org_id.
      samen_files_routes :files, Driftwood.Primitives,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/files"

  The macro mounts:

    * `GET  /<path>`      → `Samen.Web.Files.UploadLive`   (upload + file list)
    * `GET  /<path>/:id`  → `Samen.Web.Files.PreviewLive`  (file metadata preview)
    * `GET  /<path>/:id/bytes` → `Samen.Web.Files.BytesController, :serve`
      (org-scoped, plane-gated, quarantine-refused byte delivery)

  The LiveViews share a `live_session` carrying the mount. The `BytesController` route
  is mounted outside the `live_session` block (it is a plain controller action, not a
  LiveView); the host's `:browser` pipeline must include the session plug so the mount
  and current-org are readable.

  Options: as `samen_notifications_routes/3` (`:repo` required; `:domain`, `:plane`,
  `:operator_id`/`:target_org_id`, `:path` (default `/files`), `:labels`,
  `:session_name`).
  """
  defmacro samen_files_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/files")
    session_name = Keyword.get(opts, :session_name, session_name(:files, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :files,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Map.put(Keyword.get(opts, :labels) || %{}, :files_path, path)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:files, path) do
          live(sub_path, module)
        end
      end

      # The byte-serve route is a plain controller action — outside the live_session block.
      # The host's :browser pipeline (which wraps this scope) supplies the session plug so
      # current-org is readable in the controller; the MOUNT travels on the route itself
      # (`assigns:`, like the ICS route), because no host pipeline sets `:samen_mount`.
      get("#{path}/:id/bytes", Samen.Web.Files.BytesController, :serve, assigns: %{samen_mount: mount})
    end
  end

  @doc """
  Mount the framework CSV surface (WS-E E3.4; ADR-028) — the import LiveView and the
  export download route — in ONE line, on either plane.

  `namespace` is the host's mounted namespace whose DOMAIN's resources are servable
  (deny-by-default: `/csv/*/:resource` resolves only onto that domain's registered
  resources — `Samen.Web.Csv.resolve_resource/2`).

      import Samen.Web.Router

      # TENANT plane — export in the clear (own org), import via governed creates.
      samen_csv_routes :csv, Driftwood.Crm, repo: Driftwood.Repo

      # OPERATOR plane — the SAME routes; export cells render `••••` per
      # PiiResolution (AC-G15-2), import is refused row-by-row by the kernel guards.
      samen_csv_routes :csv, Driftwood.Crm,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/csv"

  The macro mounts:

    * `GET /<path>/import/:resource` → `Samen.Web.Csv.ImportLive`
    * `GET /<path>/export/:resource` → `Samen.Web.Csv.ExportController, :export`
      (org-scoped, keyset-bounded, per-plane masked CSV download)

  Options: as `samen_files_routes/3` (`:repo` required; `:domain`, `:plane`,
  `:operator_id`/`:target_org_id`, `:path` (default `/csv`), `:labels`,
  `:session_name`).
  """
  defmacro samen_csv_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/csv")
    session_name = Keyword.get(opts, :session_name, session_name(:csv, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :csv,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:csv, path) do
          live(sub_path, module)
        end
      end

      # The export download is a plain controller action — outside the live_session
      # block. The host's :browser pipeline supplies the session plug so current-org is
      # readable; the MOUNT travels on the route itself (`assigns:`, like the ICS route and
      # the files byte-serve route), because no host pipeline sets `:samen_mount`.
      get("#{path}/export/:resource", Samen.Web.Csv.ExportController, :export, assigns: %{samen_mount: mount})
    end
  end

  @doc """
  Mount the record screen of ONE governed, organisation-scoped resource (ADR-056) in ONE line, on the tenant plane.

      import Samen.Web.Router

      samen_records_routes :records, MyApp.Vertical,
        resource: MyApp.Vertical.Record,
        repo: MyApp.Repo,
        labels: @current_org_labels

  The macro mounts:

    * `GET <path>` (default `/records`) -> `Samen.Web.Records.IndexLive` (table, create form, archive / restore)
    * `POST <path>` -> `Samen.Web.Records.RecordsController, :create` (the no-JavaScript fallback of the form; the same
      governed `:create` action, the organisation and the actor from the server-side gate)

  `namespace` is the host's domain; `:resource` must be a resource of that domain (refused otherwise, at runtime too).
  Options: `:repo` and `:resource` (required); `:domain`, `:path` (default `/records`), `:labels`, `:session_name`. The screen is
  mounted on the tenant plane only: passing `plane:` with anything but `:tenant` raises `ArgumentError` when the router compiles.
  """
  defmacro samen_records_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    resource = opts |> Keyword.fetch!(:resource) |> Macro.expand(__CALLER__)

    case opts |> Keyword.get(:plane, :tenant) |> Macro.expand(__CALLER__) do
      :tenant ->
        :ok

      other ->
        raise ArgumentError,
              "samen_records_routes/3 mounts the record screen on the tenant plane only; got `plane: #{Macro.to_string(other)}`"
    end

    path = Keyword.get(opts, :path, "/records")
    session_name = Keyword.get(opts, :session_name, session_name(:records, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            resource: resource,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :records,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Plane.tenant(),
          labels: (Keyword.get(opts, :labels) || %{}) |> Map.put(:records_resource, resource) |> Map.put(:records_path, path)
        )

      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:records, path) do
          live(sub_path, module)
        end
      end

      post(path, Samen.Web.Records.RecordsController, :create, assigns: %{samen_mount: mount})
    end
  end

  @doc """
  Mount the framework `.ics` (iCalendar) export surface (F2; spec §F2/§F8 c8) —
  ONE line, on either plane. `namespace` is the host's mounted Calendar-scope
  namespace (`use Samen.Scopes.Calendar, namespace: ...` — its materialized
  `Event` resource is derived by the ADR-004 convention, same as every other
  `Samen.Web.Mount` consumer; unlike `samen_csv_routes` there is no `:resource`
  route segment — a Calendar mount serves exactly one resource).

      import Samen.Web.Router

      # TENANT plane — attendee lines in the clear (own org).
      samen_ics_routes :ics, Driftwood.Calendar, repo: Driftwood.Repo

      # OPERATOR plane — the SAME route shape, attendee lines masked per
      # PiiResolution (INV-1).
      samen_ics_routes :ics, Driftwood.Calendar,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/calendar.ics"

  Mounts `GET <path>` (default `/calendar.ics`) → `Samen.Web.Ics.ExportController,
  :export` (org-scoped, keyset-bounded, per-plane masked `text/calendar`
  download). Options: as `samen_csv_routes/3` (`:repo` required; `:domain`,
  `:plane`, `:operator_id`/`:target_org_id`, `:path`, `:labels`).
  """
  defmacro samen_ics_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/calendar.ics")

    quote bind_quoted: [kind: kind, namespace: namespace, opts: opts, path: path] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :ics,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # A plain controller action — no LiveView needed (there is no import UI
      # for ICS, only a download). Same session/mount-assign posture as the
      # CSV export route and the files byte-serve route.
      get(path, Samen.Web.Ics.ExportController, :export, assigns: %{samen_mount: mount})
    end
  end

  @doc """
  Mount the framework SEARCH surface (WS-E E4.3; ADR-027) — the ⌘K search page over
  the KERNEL `Samen.Search` engine — in ONE line, on either plane. Zero authored
  search LiveViews per vertical.

  `namespace` is the host's mounted namespace whose DOMAIN registered its searchable
  resources in a `SearchIndex` (the domain that `use`d `Samen.Scopes.Primitives` — it
  materializes `SearchIndex` + a searchable `File`, e.g. `Driftwood.Primitives`).

      import Samen.Web.Router

      # TENANT plane — the org's own search (results in the clear).
      samen_search_routes :search, Driftwood.Primitives, repo: Driftwood.Repo

      # OPERATOR / impersonation plane — the SAME page + engine; every result row's
      # vaulted fields render `••••` per PiiResolution (AC-G9-3).
      samen_search_routes :search, Driftwood.Primitives,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/search"

  The macro mounts `GET /<path>` → `Samen.Web.Search.SearchLive`. Options: as
  `samen_files_routes/3` (`:repo` required; `:domain`, `:plane`,
  `:operator_id`/`:target_org_id`, `:path` (default `/search`), `:labels`,
  `:session_name`).
  """
  defmacro samen_search_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/search")
    session_name = Keyword.get(opts, :session_name, session_name(:search, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :search,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: Keyword.get(opts, :labels)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:search, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the tenant-plane AI UI KIT (ADR-043 §5.3, T155) — the five reusable AI surfaces
  (verbs · semantic search · CRM AI · analytics · support draft) — in ONE line. A vertical
  adopts the whole tenant-facing AI plane at ≈0 authored LOC (the host's only real AI wiring
  is the provider config from ADR-043 §5.2; INV-5):

      import Samen.Web.Router

      samen_ai_routes :ai, Driftwood.Crm,
        repo: Driftwood.Repo,
        labels: %{
          ai_crm_resource: Driftwood.Crm.Company,
          ai_aggregate_resource: Driftwood.Aggregate.Mrr
        }

  The macro mounts `GET /<path>` (verbs) + `/<path>/search` + `/<path>/crm` +
  `/<path>/analytics` + `/<path>/support` under one `live_session`.

  ## Keyless / fail-honest is signposted by construction

  Every surface routes provider-bound bytes through `Samen.AI.Chokepoint` (INV-7 — the
  anti-bypass probe scans `samen_web/lib`), signposts SIMULATED vs live from the T152
  `%Completion{}.simulated` flag, and renders `Samen.AI.configuration_hint/0` verbatim on an
  unconfigured plane — never a fabricated confident answer.

  ## Grounding-resource labels (the `flags_namespace` precedent)

    * `:ai_crm_resource` — the CRM object the CRM-AI surface grounds on (masked, org-scoped);
      unset renders an honest empty state.
    * `:ai_aggregate_resource` — the `use Samen.Aggregate.Resource` projection the analytics
      ask-box queries (operator/platform-gated; a tenant plane is honestly refused).

  ## Options

    * `:repo`   — REQUIRED. The host's Ecto repo.
    * `:domain` — the host Ash domain (default: `namespace`).
    * `:plane`  — `:tenant` (default) or `:operator` (with `:operator_id`/`:target_org_id`).
      The analytics surface only returns real answers on an operator/platform plane.
    * `:path`   — the mount path prefix (default `/ai`); also carried as the `:ai_path` label
      so the in-page tab links resolve.
    * `:labels` — UI copy + the grounding-resource labels above.
    * `:session_name` — override the `live_session` name.
  """
  defmacro samen_ai_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/ai")
    session_name = Keyword.get(opts, :session_name, session_name(:ai, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      labels = Map.put(Keyword.get(opts, :labels) || %{}, :ai_path, path)

      mount =
        Samen.Web.Mount.new(
          :ai,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: labels
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:ai, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the tenant-plane AUTOMATION (workflow) BUILDER (ADR-039 §12 done-criterion 4
  UI half; T118) over a host's materialized Automation scope (`use Samen.Scopes.Automation`, T39) — in ONE line:
  `/automation`, the list of workflows, and the editor of one, `/automation/new` and `/automation/edit/:id`. With them come the pages
  of the runs (ADR-061 §6): `/automation/runs`, `/automation/runs/:id` and `/automation/decisions`, the decisions that wait for the person.

  `namespace` is the domain that holds `Workflow`, `Run`, `Transition`, `Reminder` and
  `Escalation`: `Samen.Scopes.Automation`, or the app's own domain that `use`d it.

      import Samen.Web.Router

      samen_automation_routes :automation, Samen.Scopes.Automation, repo: Driftwood.Repo

  ## TENANT PLANE ONLY (INV-2 — no `:plane` option)

  Unlike its sibling macros, this one does NOT accept a `:plane`/`:operator_id`/
  `:target_org_id` option — the mount is ALWAYS `Samen.Web.Plane.tenant()`. Automation
  is a tenant-AUTHORED surface (T39's done-criterion 4: "builder renders on tenant
  plane only"); the operator-plane counterpart is the SEPARATE, already-shipped
  `Samen.Web.Operator.AutomationHealthLive` (T42, cross-org run log + kill-switch,
  mounted via `samen_operator_routes/2`). There is structurally no code path to mount
  this builder on the operator plane.

  Every mutating affordance (create/edit a workflow, pause/resume, manual "Run now")
  runs through the SAME governed `Workflow` actions T39 shipped: the write-time
  `Samen.Automation.NonPiiPredicates` oracle refuses a vault/plaintext-PII condition
  key or action interpolation (INV-1) and the condition-key picker is sourced LIVE
  from `NonPiiPredicates.eligible_names/1` — never a hardcoded/second field list.
  Pause/resume writes the tenant `status` switch (`:draft | :active | :paused`, the
  SAME kill-switch column family T39/T42 read); it does NOT touch the operator-only
  `disabled_by_operator_at`/`disabled_reason` columns (T42's cross-org emergency stop).

  ADR-042 Class B: the workflow list renders real server HTML with JS off; authoring
  (save/pause/run-now) are `phx-click`/`phx-submit` writes that may need the socket.

  Options: as `samen_flags_routes/3`, minus `:plane`/`:operator_id`/`:target_org_id`
  (`:repo` required; `:domain`, `:path` (default `/automation`), `:labels`,
  `:session_name`).
  """
  defmacro samen_automation_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/automation")
    session_name = Keyword.get(opts, :session_name, session_name(:automation, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      mount =
        Samen.Web.Mount.new(
          :automation,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          # INV-2 — always tenant plane; see moduledoc (no :plane option exists here).
          plane: Samen.Web.Plane.tenant(),
          labels: Keyword.get(opts, :labels)
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:automation, path) do
          live(sub_path, module)
        end
      end
    end
  end

  @doc """
  Mount the framework SELF-SERVE SETTINGS surface (WS-E E5; ADR-029) — Profile,
  API keys, and a read-only Security view — in ONE line, on either plane. Zero
  authored settings LiveViews per vertical.

  `namespace` is the app's name for its IDENTITY: the domain that `use`d `Samen.Scopes.Identity`, or, once the
  app lists the framework's own domain, the `adopted_from` of its config (`Samen.Suite`) — it materializes `User` + `ApiKey` + `Membership`, e.g.
  `Driftwood.Operator`).

      import Samen.Web.Router

      # TENANT plane — a user manages their OWN account (profile in the clear; mint keys).
      samen_settings_routes :settings, Driftwood.Operator, repo: Driftwood.Repo

      # OPERATOR / impersonation plane — the SAME LiveViews; the profile's vaulted fields
      # render `••••` and a plaintext PII write is refused by WriteGuard; key mint/revoke
      # are read-only. The Security page's own controls (second factor, sign out a device) act on the
      # credential of the person who is signed in, never on one of the organisation being looked at.
      samen_settings_routes :settings, Driftwood.Operator,
        repo: Driftwood.Repo,
        plane: :operator,
        target_org_id: tenant_org_id,
        path: "/operator/settings"

  The macro mounts:

    * `GET /<path>`             → `Samen.Web.Settings.ProfileLive`
    * `GET /<path>/profile`     → `Samen.Web.Settings.ProfileLive`
    * `GET /<path>/api-keys`    → `Samen.Web.Settings.ApiKeysLive`
    * `GET /<path>/security`    → `Samen.Web.Settings.SecurityLive`
    * `GET /<path>/members`     → `Samen.Web.Settings.MembersLive`, and `POST /<path>/members/:id/role` /
      `.../remove` → `Samen.Web.Settings.MembersController`
    * `GET /<path>/privacy`, `/privacy/:id` and `/privacy/erasures` → `Samen.Web.Settings.PrivacyLive` and its two siblings, and
      `/privacy/data-map` → `Samen.Web.Settings.DataMapLive`, what the app stores, for the organization's admins; and
      `POST /<path>/privacy/:id/export` / `.../erase` → `Samen.Web.Settings.PrivacyController`
    * `GET /<path>/feedback` → `Samen.Web.Settings.FeedbackLive`, and `POST /<path>/feedback` → `Samen.Web.Settings.FeedbackController`
    * `GET /<path>/invitations` → `Samen.Web.Settings.InvitationsLive` (ADR-035 §5 A5)
    * `GET /<path>/reveal-approvals` → `Samen.Web.Settings.RevealApprovalsLive`, and
      `POST /<path>/reveal-approvals/:request_id/approve` / `.../deny` → `Samen.Web.Settings.RevealApprovalsController`
      (ADR-056 D4; mount this macro behind a pipeline with `protect_from_forgery`, as a generated app does)

  The current user comes from the session: the legacy `session["samen_current_user"]`, else the
  spine session's per-org `Identity.User` (`samen_session_token`). The `?user=` param and the
  `:current_user_id` mount label are DISARMED-ONLY dev legs.

  Options: as `samen_files_routes/3` (`:repo` required; `:domain`, `:plane`,
  `:operator_id`/`:target_org_id`, `:path` (default `/settings`), `:labels`,
  `:session_name`), plus `:spine_sessions` (ADR-035 §4.3, default `false`) — the
  EXPLICIT opt-in that flips the Security surface from its honest "managed by
  your identity provider" placeholders to the real session list + revoke
  controls once the host's `namespace` actually mounts the framework spine's
  `Identity.Session` (never inferred from compilation alone — see
  `Samen.Web.Settings.SecurityLive`) and mounts the change-password page at
  `/settings/security/password` (`Samen.Web.Settings.PasswordLive`), plus `:spine_totp` (ADR-035 §5 A7, default
  `false`) — the EXPLICIT opt-in that mounts `/settings/security/2fa` →
  `Samen.Web.Auth.TotpEnrollLive` and flips SecurityLive's 2FA placeholder to a
  real enrollment link (wire it only when `namespace` mounts the spine's
  `Credential`; never inferred, same posture as `:spine_sessions`).
  """
  defmacro samen_settings_routes(kind, namespace, opts \\ []) do
    kind = Macro.expand(kind, __CALLER__)
    path = Keyword.get(opts, :path, "/settings")
    session_name = Keyword.get(opts, :session_name, session_name(:settings, path))

    quote bind_quoted: [
            kind: kind,
            namespace: namespace,
            opts: opts,
            path: path,
            session_name: session_name
          ] do
      _ = kind

      # ADR-035 §4.3 — `settings_path` lets SecurityLive build the revoke-form
      # `action=` URLs without hardcoding this macro's mount path; `spine_sessions`
      # is the EXPLICIT opt-in (default false) that flips SecurityLive from its
      # honest "managed by your identity provider" placeholders to the real
      # session list + revoke controls (RP-ST-4's honesty inversion, ADR-035
      # §4.3 — real ONLY when a host deliberately turns this on, never inferred
      # from whether `Identity.Session` happens to be compiled in the mount).
      # ADR-035 §5 A7 — `spine_totp` (default false) is the EXPLICIT opt-in that
      # flips SecurityLive's "Two-factor authentication — managed by your identity
      # provider" placeholder into a REAL enrollment affordance AND mounts the
      # `/settings/security/2fa` → `TotpEnrollLive` route. A host wires this ONLY
      # when its `namespace` actually mounts the framework Identity spine's
      # `Credential` (TOTP columns) — never inferred from compilation (the SAME
      # honesty posture as `spine_sessions`). Absent it, this surface is
      # byte-for-byte unchanged (the `settings_surface_test.exs` RP-ST-4 default).
      spine_totp = Keyword.get(opts, :spine_totp, false)
      spine_sessions = Keyword.get(opts, :spine_sessions, false)

      labels =
        (Keyword.get(opts, :labels) || %{})
        |> Map.put(:settings_path, path)
        |> Map.put(:spine_sessions, spine_sessions)
        |> Map.put(:spine_totp, spine_totp)

      mount =
        Samen.Web.Mount.new(
          :settings,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          plane: Samen.Web.Router.__plane__(opts),
          labels: labels
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        for {sub_path, module} <- Samen.Web.Router.__routes__(:settings, path) do
          live(sub_path, module)
        end

      end

      # ADR-035 §5 A7 — the self-service TOTP-enrollment surface. Mounted ONLY
      # under the `spine_totp` opt-in (a host with the Identity spine): a
      # tenant-plane LiveView over the same `:settings` mount whose namespace
      # materializes `Credential`/`User`. Before this route TotpEnrollLive had
      # NO HTTP mount anywhere — 2FA was fail-closed but unreachable in prod.
      #
      # B-SEC / S3 — it rides its OWN `live_session` carrying
      # `{Samen.Web.Auth, :ensure_authenticated}`, NOT the sibling settings session. Enrollment
      # acts on a CREDENTIAL (disable 2FA · re-enroll a secret · regenerate recovery codes), so
      # the boundary is AUTHENTICATION, unconditionally — not the tenant gate, which relaxes in
      # the disarmed dev posture. Before this split the route sat in a hook-less `live_session`,
      # so `socket.assigns.samen_credential_id` was never populated and
      # `TotpEnrollLive` fell through to `params["credential_id"]`: an unauthenticated 2FA strip
      # on ANY credential. Phoenix forbids nesting `live_session`s, so this is a sibling block —
      # navigating between /settings and /settings/security/2fa is a full page load, which is the
      # correct posture for a step across an authentication boundary.
      if spine_totp do
        live_session :"#{session_name}_totp",
          layout: {Samen.Web.Layouts, :app},
          on_mount: [{Samen.Web.Auth, :ensure_authenticated}],
          session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
          live("#{path}/security/2fa", Samen.Web.Auth.TotpEnrollLive)
        end
      end

      # Changing one's own password: the framework keeps the passwords only on a host whose sessions it keeps, so the page and
      # its POST exist only under `spine_sessions`. Like two-factor it acts on a CREDENTIAL, so it requires a signed-in person.
      if spine_sessions do
        live_session :"#{session_name}_password",
          layout: {Samen.Web.Layouts, :app},
          on_mount: [{Samen.Web.Auth, :ensure_authenticated}],
          session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
          live("#{path}/security/password", Samen.Web.Settings.PasswordLive)
          live("#{path}/security/email", Samen.Web.Settings.EmailLive)
          live("#{path}/security/delete-account", Samen.Web.Settings.DeleteAccountLive)
        end

        # after the account is gone: nobody is signed in
        live_session :"#{session_name}_account_deleted",
          layout: {Samen.Web.Layouts, :app},
          on_mount: [{Samen.Web.Language, :page}],
          session: {Samen.Web.Language, :page_session, [%{"samen_mount" => Samen.Web.Mount.to_session(mount)}]} do
          live("#{path}/account-deleted", Samen.Web.Settings.AccountDeletedLive)
        end

        post("#{path}/security/password", Samen.Web.Settings.PasswordController, :update, private: %{samen_mount: mount})
        post("#{path}/security/email", Samen.Web.Settings.EmailController, :update, private: %{samen_mount: mount})
        post("#{path}/security/delete-account", Samen.Web.Settings.DeleteAccountController, :delete, private: %{samen_mount: mount})
      end

      # The language and the time zone of the person and of the organization, chosen on the profile (`Samen.Web.Settings.LanguageForms`).
      post("#{path}/language", Samen.Web.Settings.LanguageController, :person, assigns: %{samen_mount: mount})
      post("#{path}/language/organization", Samen.Web.Settings.LanguageController, :organization, assigns: %{samen_mount: mount})
      post("#{path}/time-zone", Samen.Web.Settings.LanguageController, :person_time_zone, assigns: %{samen_mount: mount})
      post("#{path}/time-zone/organization", Samen.Web.Settings.LanguageController, :organization_time_zone, assigns: %{samen_mount: mount})

      # ADR-035 §4.3/§5 A4 — Settings/Security's session revoke controls. A
      # LiveView cannot set a cookie mid-mount, so these two POSTs go through
      # `Samen.Web.Auth.SessionController` (the SessionController precedent).
      # Live ONLY when `namespace` mounts the framework spine's `Identity.Session`
      # — a settings namespace that does not is unaffected (the routes exist but
      # 404/error only if actually hit, exactly as honest as SecurityLive's own
      # "managed by your identity provider" fallback when the spine isn't there).
      post("#{path}/security/sessions/:id/revoke", Samen.Web.Auth.SessionController, :revoke,
        private: %{samen_mount: mount}
      )

      post("#{path}/security/sessions/revoke_others", Samen.Web.Auth.SessionController, :revoke_others,
        private: %{samen_mount: mount}
      )

      # ADR-056 D4 — the no-JS POST form of a reveal decision: the same `RevealDecision.decide/5` as the page's events.
      post("#{path}/reveal-approvals/:request_id/approve", Samen.Web.Settings.RevealApprovalsController, :approve,
        assigns: %{samen_mount: mount}
      )

      post("#{path}/reveal-approvals/:request_id/deny", Samen.Web.Settings.RevealApprovalsController, :deny,
        assigns: %{samen_mount: mount}
      )

      post("#{path}/feedback", Samen.Web.Settings.FeedbackController, :create, assigns: %{samen_mount: mount})

      # The members page's two writes, plain POSTs with and without JavaScript.
      post("#{path}/members/:id/role", Samen.Web.Settings.MembersController, :role, assigns: %{samen_mount: mount})
      post("#{path}/members/:id/remove", Samen.Web.Settings.MembersController, :remove, assigns: %{samen_mount: mount})

      # The privacy pages: the export (the answer is the file) and the erasure. `search` serves a browser without JavaScript; its
      # request carries a name, so it is not logged.
      post("#{path}/privacy/search", Samen.Web.Settings.PrivacyController, :search, assigns: %{samen_mount: mount}, log: false)
      post("#{path}/privacy/:id/export", Samen.Web.Settings.PrivacyController, :export, assigns: %{samen_mount: mount})
      post("#{path}/privacy/:id/erase", Samen.Web.Settings.PrivacyController, :erase, assigns: %{samen_mount: mount})

      # ADR-035 §5 A7 + T110 — the no-JS POST fallbacks for TOTP enrollment,
      # emitted ONLY under `spine_totp` (paired with the GET enroll LiveView
      # above). Samen ships no client JS, so the enroll confirm form's native
      # submit was a GET that would leak the 6-digit TOTP code into the URL;
      # `Samen.Web.Auth.TotpEnrollController` gives it a real POST (code in the
      # body) and hands one-time recovery codes back via flash, never a URL.
      if spine_totp do
        post("#{path}/security/2fa", Samen.Web.Auth.TotpEnrollController, :confirm,
          private: %{samen_mount: mount, samen_totp_enroll_path: "#{path}/security/2fa"}
        )

        post("#{path}/security/2fa/recovery_codes", Samen.Web.Auth.TotpEnrollController, :regenerate,
          private: %{samen_mount: mount, samen_totp_enroll_path: "#{path}/security/2fa"}
        )

        post("#{path}/security/2fa/disable", Samen.Web.Auth.TotpEnrollController, :disable,
          private: %{samen_mount: mount, samen_totp_enroll_path: "#{path}/security/2fa"}
        )
      end
    end
  end

  @doc """
  Mount the framework IDENTITY-SPINE pre-actor auth surfaces — self-serve
  registration (A1), email verification (A2), and password reset (A3) — in
  ONE line:

      import Samen.Web.Router

      scope "/" do
        pipe_through :browser
        samen_auth_routes namespace: Driftwood.Operator, repo: Driftwood.Repo
      end

  Declares:

    * `GET /signup`        → `Samen.Web.Auth.RegistrationLive` (ADR-035 §5 A1)
    * `GET /verify/code`   → `Samen.Web.Auth.ConfirmCodeLive` — the six-digit code step shown right after sign-up and
      before the first sign-in (declared before `/verify/:token`, which would otherwise take `code` for a token)
    * `GET /verify/:token` → `Samen.Web.Auth.ConfirmLive` (ADR-035 §5 A2)
    * `GET /reset`         → `Samen.Web.Auth.ResetRequestLive` (ADR-035 §5 A3)
    * `GET /reset/:token`  → `Samen.Web.Auth.ResetLive` (ADR-035 §5 A3)
    * `GET /login`         → `Samen.Web.Auth.LoginLive` (ADR-035 §5 A4)
    * `POST /login`        → `Samen.Web.Auth.SessionController.create/2` (ADR-035 §5 A4)
    * `GET /2fa`           → `Samen.Web.Auth.TotpChallengeLive` (ADR-035 §5 A7 — the
      second-factor interstitial; only reached when `create/2` finds
      `Credential.totp_enabled_at` set)
    * `POST /2fa`          → `Samen.Web.Auth.SessionController.verify_totp/2` (ADR-035 §5 A7)
    * `POST /logout`       → `Samen.Web.Auth.SessionController.delete/2` (ADR-035 §5 A4;
      POST-only since verifier R6 — logout REVOKES the session row, writes an
      `auth.logout` audit event and renews the session, the exact state-changing-GET
      class S7 closed for the org switch. Callers submit a zero-JS CSRF-token
      `<form method="post">`; the host `:browser` pipeline's `protect_from_forgery`
      enforces it)
    * `GET /logout`        → `Samen.Web.Auth.SessionController.stale_logout_get/2` — the
      stale-safe landing for old bookmarks/prefetchers: redirects WITHOUT revoking,
      auditing, or renewing (a forged/prefetched GET can never end a session)
    * `GET /invite/:token` → `Samen.Web.Auth.InviteAcceptLive` (ADR-035 §5 A5)

  The no-JS HTTP POST fallbacks (T110 — Samen ships no client JS, so every
  `phx-submit`-only form must have a real `method="post"` action or its native
  submit leaks credentials into the URL as a GET):

    * `POST /signup`        → `Samen.Web.Auth.AccountController.register/2` (A1)
    * `POST /verify/code`   → `Samen.Web.Auth.SessionController.verify_code/2` (the code page; a right code signs in)
    * `POST /verify/code/resend` → `Samen.Web.Auth.AccountController.resend_code/2` ("Send a new code")
    * `POST /reset`         → `Samen.Web.Auth.AccountController.request_reset/2` (A3)
    * `POST /reset/:token`  → `Samen.Web.Auth.AccountController.reset/2` (A3)
    * `POST /invite/:token` → `Samen.Web.Auth.AccountController.accept_invite/2` (A5)

  ## Optional OIDC (ADR-035 §5 A6)

  Pass `oidc: [:google]` to additionally mount the OPTIONAL OIDC endpoints:

    * `GET /auth/oidc/:provider`          → `Samen.Web.Auth.OidcController.request/2`
    * `GET /auth/oidc/:provider/callback` → `Samen.Web.Auth.OidcController.callback/2`

  An ABSENT/empty `oidc:` emits NEITHER route (the module-absent contract). IdP
  credentials come from app config (`config :samen_web, Samen.Web.Auth.Oidc,
  providers: %{google: [client_id: ..., client_secret: ..., signup: true]}`; a
  provider entry also takes `trust_email: true` (the boolean, default `false`) for a directory the operator controls that
  never sends `email_verified`, whose absent claim then counts as confirmed); an
  unconfigured provider fail-honests `{:error, :not_configured}` (never a dead
  button). `oidc_config:` is an optional compile-time literal override (tests) and
  `oidc_path:` overrides the `/auth/oidc` prefix.

  **Pre-actor public** (ADR-035 §6): no `plane:`/`operator_id:` options — none
  of these surfaces render org data. `:namespace` is the host's Identity
  mount (the SAME namespace `use Samen.Scopes.Identity, namespace: ...`
  materialized `Org`/`Credential`/`User`/`Membership`/`AuthToken`/`Session`/
  `Invitation` into); `:repo` is required. `:signup_path`/`:verify_path`/
  `:reset_path`/`:login_path`/`:logout_path`/`:invite_path`/`:email_change_path`/`:totp_path`
  override the defaults (`/signup`, `/verify`, `/reset`, `/login`, `/logout`,
  `/invite`, `/email`, `/2fa`) independently; `:path` (legacy, T02) is still honored as
  the signup path override alone. `:labels` — OPTIONAL host label overrides merged onto
  this mount (PP-7, Batch 3 NAV-REACHABILITY) — e.g. `tenant_landing:` (see
  `Samen.Web.Auth.SessionController`'s `finish_login/6` moduledoc). The framework's own
  path labels above always win on a name collision.
  """
  defmacro samen_auth_routes(opts \\ []) do
    signup_path = Keyword.get(opts, :signup_path, Keyword.get(opts, :path, "/signup"))
    verify_path = Keyword.get(opts, :verify_path, "/verify")
    reset_path = Keyword.get(opts, :reset_path, "/reset")
    login_path = Keyword.get(opts, :login_path, "/login")
    logout_path = Keyword.get(opts, :logout_path, "/logout")
    invite_path = Keyword.get(opts, :invite_path, "/invite")
    email_change_path = Keyword.get(opts, :email_change_path, "/email")
    # ADR-035 §5 A7 — the 2FA interstitial, mounted UNCONDITIONALLY like
    # `/login` (never opt-in): a host with no credential ever enrolling 2FA
    # simply never reaches it (`SessionController.create/2` only redirects
    # here when `Credential.totp_enabled_at` is set).
    totp_path = Keyword.get(opts, :totp_path, "/2fa")
    session_name = Keyword.get(opts, :session_name, session_name(:auth, signup_path))

    # ADR-035 §5 A6 — the OPTIONAL OIDC module. `oidc:` names the enabled
    # providers (e.g. `oidc: [:google]`); an EMPTY/ABSENT list emits NO
    # `/auth/oidc` routes at all (the module-absent contract, done-criterion 2).
    # `oidc_config` is an OPTIONAL compile-time literal override handed to the
    # controller (mainly the test stub); `nil` → the controller falls back to
    # app env (`config :samen_web, Samen.Web.Auth.Oidc, providers: %{...}`).
    oidc_providers = Keyword.get(opts, :oidc, [])
    oidc_enabled? = oidc_providers != []
    oidc_config = Keyword.get(opts, :oidc_config)
    oidc_base = Keyword.get(opts, :oidc_path, "/auth/oidc")

    quote bind_quoted: [
            opts: opts,
            signup_path: signup_path,
            verify_path: verify_path,
            reset_path: reset_path,
            login_path: login_path,
            logout_path: logout_path,
            invite_path: invite_path,
            email_change_path: email_change_path,
            totp_path: totp_path,
            session_name: session_name,
            oidc_enabled?: oidc_enabled?,
            oidc_providers: oidc_providers,
            oidc_config: oidc_config,
            oidc_base: oidc_base
          ] do
      mount =
        Samen.Web.Mount.new(
          :auth,
          Keyword.fetch!(opts, :namespace),
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, Keyword.fetch!(opts, :namespace)),
          # T110 — the pre-actor LiveViews resolve their real `<form action=>`
          # off these labels so a host-overridden path stays consistent between
          # the GET `live(...)` and the paired POST controller route.
          #
          # PP-7 (Batch 3 NAV-REACHABILITY) — `Keyword.get(opts, :labels, %{})` is merged
          # in FIRST so a host may add its own keys (e.g. `tenant_landing:` — the path
          # `Samen.Web.Auth.SessionController.finish_login/6` falls back to when a login
          # carries no `return_to`, instead of the framework's neutral `"/"` default) WITHOUT
          # touching this macro; the framework's own literal keys below still WIN on any
          # name collision (a host cannot override `login_path`/etc through this seam).
          labels:
            Map.merge(Keyword.get(opts, :labels, %{}), %{
              login_path: login_path,
              totp_path: totp_path,
              signup_path: signup_path,
              reset_path: reset_path,
              invite_path: invite_path,
              email_change_path: email_change_path,
              # T126 — `ConfirmLive` rebuilds its own `/verify/:token` path off this
              # label to redirect to the `?verified=1`/`?error=` status flag after
              # the single-use consume (the double-mount guard).
              verify_path: verify_path,
              # The six-digit code page; `ConfirmCodeLive` builds its form actions off this label.
              confirm_code_path: "#{verify_path}/code",
              # The sign-in page links to each of them that is configured.
              oidc_providers: Map.new(oidc_providers, &{to_string(&1), "#{oidc_base}/#{&1}"})
            })
        )

      # Nobody is signed in here, so the language of the browser travels in the session of the page (`Samen.Web.Language`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.Language, :page}],
        session: {Samen.Web.Language, :page_session, [%{"samen_mount" => Samen.Web.Mount.to_session(mount)}]} do
        live(signup_path, Samen.Web.Auth.RegistrationLive)
        live("#{verify_path}/code", Samen.Web.Auth.ConfirmCodeLive)
        live("#{verify_path}/:token", Samen.Web.Auth.ConfirmLive)
        live(reset_path, Samen.Web.Auth.ResetRequestLive)
        live("#{reset_path}/:token", Samen.Web.Auth.ResetLive)
        live(login_path, Samen.Web.Auth.LoginLive)
        live(totp_path, Samen.Web.Auth.TotpChallengeLive)
        live("#{invite_path}/:token", Samen.Web.Auth.InviteAcceptLive)
        live("#{email_change_path}/:token", Samen.Web.Auth.EmailChangeLive)
      end

      # ADR-035 §5 A4/A7 — sign-in/out/2fa-verify are plain controller writes
      # (a LiveView cannot set a cookie mid-mount): `private: %{samen_mount:
      # ..., samen_login_path: ..., samen_totp_path: ...}` gives the
      # controller the SAME per-host parameterization the live_session above
      # carries, without a hardcoded host module (the `samen_module_routes`
      # pattern, for a Plug route).
      post(login_path, Samen.Web.Auth.SessionController, :create,
        private: %{
          samen_mount: mount,
          samen_login_path: login_path,
          samen_totp_path: totp_path,
          samen_code_path: "#{verify_path}/code"
        }
      )

      post(totp_path, Samen.Web.Auth.SessionController, :verify_totp,
        private: %{samen_mount: mount, samen_login_path: login_path, samen_totp_path: totp_path}
      )

      # The six-digit code step before the first sign-in: a right code continues through the SAME `finish_login` a
      # right password does; the sign-in of an unconfirmed account is sent to this page by `create/2`.
      post("#{verify_path}/code", Samen.Web.Auth.SessionController, :verify_code,
        private: %{
          samen_mount: mount,
          samen_login_path: login_path,
          samen_totp_path: totp_path,
          samen_code_path: "#{verify_path}/code"
        }
      )

      # R6 (the S7 class, logout instance): logout is a session-row REVOKE + audit
      # write + session renew — a state change, so it rides a CSRF-protected POST.
      # The GET path stays mounted but STALE-SAFE: `stale_logout_get/2` redirects
      # without revoking/auditing/renewing, so an `<img src=/logout>` or a link
      # prefetcher can never end the viewer's session.
      post(logout_path, Samen.Web.Auth.SessionController, :delete,
        private: %{samen_mount: mount, samen_login_path: login_path, samen_totp_path: totp_path}
      )

      get(logout_path, Samen.Web.Auth.SessionController, :stale_logout_get,
        private: %{samen_mount: mount, samen_login_path: login_path, samen_totp_path: totp_path}
      )

      # ADR-035 §5 A1/A3/A5 + T110 — the no-JS HTTP POST fallbacks for the
      # PRE-ACTOR identity LiveViews. Since ADR-042 the LiveView client ships, so
      # with JS these forms enhance in place; but this spine is Class A (ADR-042
      # §5) — its controller-POST fallback is a BINDING no-JS floor, so every
      # `phx-submit` form also degrades to a native HTML submit. Registration's
      # native submit was a **GET** — it leaked the plaintext password into the
      # URL query string (T110 escalation). Each POST below pairs a real
      # controller WRITE with the matching GET `live(...)` above, EXACTLY as
      # `login`/`2fa` already pair with `SessionController`, so every credential
      # (and the new/reset/invite password) rides the POST body, never the URL.
      # `Samen.Web.Auth.AccountController` re-runs the mutation server-side and
      # enforces the ADR-038 §6.3 rate limits at this authoritative site (a
      # no-JS POST bypasses the LiveView's inline guard entirely).
      post(signup_path, Samen.Web.Auth.AccountController, :register,
        private: %{samen_mount: mount, samen_signup_path: signup_path, samen_code_path: "#{verify_path}/code"}
      )

      post(reset_path, Samen.Web.Auth.AccountController, :request_reset,
        private: %{samen_mount: mount, samen_reset_path: reset_path}
      )

      # A2 — resend the verify link (`Samen.Identity.Confirm.resend/2`). One answer for a known, an unknown and an
      # already-verified address; rate-limited by `:token_request_account`.
      post("#{verify_path}/resend", Samen.Web.Auth.AccountController, :resend_verification,
        private: %{samen_mount: mount, samen_signup_path: signup_path}
      )

      # A new code from the code page (the marker in the session names the address); the same request limit.
      post("#{verify_path}/code/resend", Samen.Web.Auth.AccountController, :resend_code,
        private: %{samen_mount: mount, samen_login_path: login_path, samen_code_path: "#{verify_path}/code"}
      )

      # The link of the mail: the page asks, this POST confirms. After the fixed paths below `verify_path`.
      post("#{verify_path}/:token", Samen.Web.Auth.AccountController, :confirm_email, private: %{samen_mount: mount})

      post("#{reset_path}/:token", Samen.Web.Auth.AccountController, :reset,
        private: %{samen_mount: mount, samen_reset_path: reset_path}
      )

      post("#{invite_path}/:token", Samen.Web.Auth.AccountController, :accept_invite,
        private: %{samen_mount: mount, samen_invite_path: invite_path}
      )

      # The link to a new sign-in address (`Samen.Identity.EmailChange`): the page asks, the POST changes.
      post("#{email_change_path}/:token", Samen.Web.Auth.EmailChangeController, :confirm, private: %{samen_mount: mount})

      # ADR-035 §5 A6 — the OPTIONAL OIDC request + callback endpoints, emitted
      # ONLY when `oidc:` named ≥1 provider. A host that did not opt in has NONE
      # of these routes (the module-absent probe). Plain controller routes (the
      # flow is cookie/session writes on real HTTP responses — the
      # SessionController precedent); `private:` carries the same per-host mount +
      # the OIDC provider config, so the controller never hardcodes a host module.
      if oidc_enabled? do
        get("#{oidc_base}/:provider/callback", Samen.Web.Auth.OidcController, :callback,
          private: %{
            samen_mount: mount,
            samen_login_path: login_path,
            samen_oidc_config: oidc_config
          }
        )

        get("#{oidc_base}/:provider", Samen.Web.Auth.OidcController, :request,
          private: %{
            samen_mount: mount,
            samen_login_path: login_path,
            samen_oidc_config: oidc_config
          }
        )
      end
    end
  end

  @doc """
  Mount the development mailbox (`GET /dev/mailbox`, `GET /dev/mailbox/:id`) — the pages that show the mail
  `Samen.Delivery.LocalSink` captured, so a developer can follow a sign-up or invite link without a mail server:

      import Samen.Web.Router

      scope "/" do
        samen_dev_mailbox_routes()
      end

  The macro expands to NO routes unless `config :samen_web, dev_mailbox: true` is set when the router is compiled
  (the generated `config/dev.exs` and `config/test.exs` set it; `config/prod.exs` and `config/runtime.exs` never
  do). A production build refuses to start with the flag set or with the sink as its delivery adapter
  (`Samen.Delivery.ProdGuard`).
  """
  defmacro samen_dev_mailbox_routes do
    quote do
      if Application.compile_env(:samen_web, :dev_mailbox, false) == true do
        get("/dev/mailbox", Samen.Web.DevMailboxController, :index)
        get("/dev/mailbox/:id", Samen.Web.DevMailboxController, :show)
      end
    end
  end

  @doc """
  Mount the framework ONBOARDING WIZARD (ADR-035 §5 A8; spec §WS-A A8) —
  `GET /onboarding` → `Samen.Web.Onboarding.WizardLive` — in ONE line:

      import Samen.Web.Router

      scope "/" do
        pipe_through :browser
        samen_onboarding_routes Driftwood.Operator, repo: Driftwood.Repo
      end

  `namespace`/`:repo` are the SAME Identity mount `samen_auth_routes`/
  `samen_settings_routes` use (the mount rides the `:settings` scope_kind —
  the `samen_settings_routes`/T05 `InvitationsLive` precedent: the wizard
  reads/writes `Org` + embeds the invite step over the SAME materialized
  Identity resources, no new scope_kind needed). Tenant plane (ADR-035 §6 —
  own-org writes only).

  ## Options

    * `:repo`         — REQUIRED. The host's Ecto repo.
    * `:domain`        — the host Ash domain (default: `namespace`).
    * `:path`          — the mount path (default `/onboarding`).
    * `:plan_labels`   — OPTIONAL `{mod, fun, args}` — the WS-B billing
      hookup point (ADR-035 §5 A8/§7 INV-4). Called as `apply(mod, fun, args
      ++ [org_id])`, expected to return `[%{key:, label:}, ...]`. ABSENT →
      the wizard's plan-selection step renders the HONEST "no plans
      configured" empty state — never a fabricated plan list.
    * `:labels`        — optional additional UI copy overrides, merged under
      `:plan_labels`.
  """
  defmacro samen_onboarding_routes(namespace, opts \\ []) do
    path = Keyword.get(opts, :path, "/onboarding")
    session_name = Keyword.get(opts, :session_name, session_name(:onboarding, path))

    quote bind_quoted: [namespace: namespace, opts: opts, path: path, session_name: session_name] do
      labels =
        (Keyword.get(opts, :labels) || %{})
        |> Map.put(:plan_labels, Keyword.get(opts, :plan_labels))

      mount =
        Samen.Web.Mount.new(
          :settings,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          labels: labels
        )

      # B-SEC / S1 — the TENANT authz gate. Every tenant `live_session` carries
      # `{Samen.Web.TenantAuthz, :require_tenant}`: the on_mount `:halt` is the ONLY
      # thing that preempts `handle_params/3` on the initial DEAD RENDER (LV 1.2.9,
      # `deps/phoenix_live_view/.../static.ex:155,320-355`), and the hook PINS the org
      # authority so a client `?org=` can only SELECT among the authenticated
      # principal's authorized orgs (`Samen.Web.CurrentOrg.reresolve/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        live(path, Samen.Web.Onboarding.WizardLive)
      end

      # T110 — no-JS HTTP POST fallbacks for the wizard's Continue / Send-invite
      # / Finish actions (Samen ships no client JS, so the `phx-submit`/`phx-click`
      # controls are inert in a real browser — persona F2). Skip needs NO route:
      # it is a plain GET `<.link patch>` to the next step. Each write redirects
      # back to `GET #{path}?...&step=<next>`. `Samen.Web.Onboarding.WizardController`
      # reconstructs the SAME own-org actor scope WizardLive builds.
      post("#{path}/name_org", Samen.Web.Onboarding.WizardController, :name_org,
        private: %{samen_mount: mount, samen_onboarding_path: path}
      )

      post("#{path}/plan", Samen.Web.Onboarding.WizardController, :select_plan,
        private: %{samen_mount: mount, samen_onboarding_path: path}
      )

      post("#{path}/invite", Samen.Web.Onboarding.WizardController, :invite,
        private: %{samen_mount: mount, samen_onboarding_path: path}
      )

      post("#{path}/finish", Samen.Web.Onboarding.WizardController, :finish,
        private: %{samen_mount: mount, samen_onboarding_path: path}
      )
    end
  end

  @doc """
  Mount the page a person lands on after signing in (`GET /home` → `Samen.Web.Home.HomeLive`) in ONE line:

      import Samen.Web.Router

      scope "/" do
        pipe_through :browser
        samen_home_routes Driftwood.Operator, repo: Driftwood.Repo, labels: @current_org_labels
      end

  The page names the signed-in person's own organisation, their name and their role, and sends an administrator of
  an organisation that has not finished setup to the setup wizard first (see `Samen.Web.Home.HomeLive`). Point sign-in at
  it with the `tenant_landing` label of `samen_auth_routes` (`labels: %{tenant_landing: "/home"}`).

  Same Identity mount and same TENANT gate as `samen_onboarding_routes/2`: the `live_session` carries
  `{Samen.Web.TenantAuthz, :require_tenant}`, so on an enforcing host a signed-out request is a redirect to the
  login page before anything renders, and `?org=` only selects among the organisations the person belongs to.

  ## Options

    * `:repo`            — REQUIRED. The host's Ecto repo.
    * `:domain`          — the host Ash domain (default: `namespace`).
    * `:path`            — the mount path (default `/home`).
    * `:onboarding_path` — where the setup wizard is mounted (default `/onboarding`).
    * `:labels`          — the host's current-org labels (`@current_org_labels`: `:authn`, `:identity_namespace`, ...).
  """
  defmacro samen_home_routes(namespace, opts \\ []) do
    path = Keyword.get(opts, :path, "/home")
    session_name = Keyword.get(opts, :session_name, session_name(:home, path))

    quote bind_quoted: [namespace: namespace, opts: opts, path: path, session_name: session_name] do
      # The host's own `:onboarding_path` label wins over the option's default.
      labels =
        Map.merge(
          %{onboarding_path: Keyword.get(opts, :onboarding_path, "/onboarding")},
          Keyword.get(opts, :labels) || %{}
        )

      mount =
        Samen.Web.Mount.new(
          :settings,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          labels: labels
        )

      # The TENANT authz gate, exactly as every tenant `live_session` carries it (see `samen_onboarding_routes/2`).
      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        live(path, Samen.Web.Home.HomeLive)
      end
    end
  end

  @doc """
  Mount the page where an organisation sees and starts its plan with the app's own company (`GET /plan` →
  `Samen.Web.Billing.PlanLive`) in ONE line:

      samen_plan_routes Driftwood.Operator, repo: Driftwood.Repo, labels: @current_org_labels

  `namespace` is the OPERATOR namespace: the plans on sale and the subscriptions are its rows (`Samen.Billing.Platform`), in
  the organisation `config otp_app, :operator_org_id` names. It is not the Billing suite (`samen_module_routes(:billing, ...)`),
  where an organisation bills its own customers.

  Same TENANT gate as every tenant page: signed out, an enforcing host redirects to sign-in before anything renders.

  ## Options

    * `:repo`   — REQUIRED. The host's Ecto repo.
    * `:domain` — the host Ash domain (default: `namespace`).
    * `:path`   — the mount path (default `/plan`).
    * `:labels` — the host's current-org labels (`@current_org_labels`), with the operator org seam: `:otp_app` or
      `:operator_org_id`.
  """
  defmacro samen_plan_routes(namespace, opts \\ []) do
    path = Keyword.get(opts, :path, "/plan")
    session_name = Keyword.get(opts, :session_name, session_name(:plan, path))

    quote bind_quoted: [namespace: namespace, opts: opts, path: path, session_name: session_name] do
      mount =
        Samen.Web.Mount.new(
          :settings,
          namespace,
          Keyword.fetch!(opts, :repo),
          domain: Keyword.get(opts, :domain, namespace),
          labels: Keyword.get(opts, :labels) || %{}
        )

      live_session session_name,
        layout: {Samen.Web.Layouts, :app},
        on_mount: [{Samen.Web.TenantAuthz, :require_tenant}],
        session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)} do
        live(path, Samen.Web.Billing.PlanLive)
      end
    end
  end

  @doc false
  # ADR-035 §5 A6 — the OIDC route table the `samen_auth_routes` macro emits, as a
  # pure function so the module-absent contract is directly unit-testable: an
  # EMPTY provider list yields NO routes (done-criterion 2), a non-empty one
  # yields the request + callback endpoints. `providers` is the `oidc:` opt.
  def __oidc_routes__(providers, base \\ "/auth/oidc")

  def __oidc_routes__([], _base), do: []
  def __oidc_routes__(nil, _base), do: []

  def __oidc_routes__(providers, base) when is_list(providers) do
    [
      {"#{base}/:provider/callback", Samen.Web.Auth.OidcController, :callback},
      {"#{base}/:provider", Samen.Web.Auth.OidcController, :request}
    ]
  end

  @doc """
  Mount the framework SESSION endpoint that writes the current org (ADR-013 §4.3) in ONE line.

      import Samen.Web.Router

      scope "/" do
        pipe_through :browser
        samen_session_routes()
      end

  Declares `POST /session/org/:org_id` → `Samen.Web.SessionController.put_current_org/2`, the
  target of the workspace switcher + the operator "Open account →" clear act-as. Every vertical
  inherits the same durable current-org write. `:path` overrides the default `/session/org`.

  POST-only (luminary S7/S16): the org switch is a session WRITE, so it is CSRF-protected —
  callers submit a zero-JS `<form method="post">` with the Phoenix `_csrf_token`, and the host
  `:browser` pipeline's `protect_from_forgery` enforces it. The macro ALSO declares
  `GET  /session/org/:org_id` → `SessionController.stale_get/2`, the stale-safe landing for
  old bookmarks/prefetchers: it redirects WITHOUT touching the session, so a forged/prefetched
  GET can never flip the viewer's org. Verticals inherit both at 0 authored LOC.

  With `:namespace` (the Identity mount), `:repo` and `:labels` (the current-org labels every tenant mount carries) a
  switch to an organisation the person belongs to is recorded as that organisation's activity
  (`Samen.Web.SignedInEvent`). Without them the switch works the same and records nothing.
  """
  defmacro samen_session_routes(opts \\ []) do
    quote bind_quoted: [opts: opts] do
      path = Keyword.get(opts, :path, "/session/org")

      mount =
        if namespace = Keyword.get(opts, :namespace),
          do:
            Samen.Web.Mount.new(:settings, namespace, Keyword.fetch!(opts, :repo),
              domain: Keyword.get(opts, :domain, namespace),
              labels: Keyword.get(opts, :labels) || %{}
            )

      post("#{path}/:org_id", Samen.Web.SessionController, :put_current_org, assigns: %{samen_mount: mount})
      get("#{path}/:org_id", Samen.Web.SessionController, :stale_get)
    end
  end

  @doc """
  Mount the framework Prometheus scrape endpoint (WS-F5 F5.1) — `GET /metrics` — in ONE
  line. Every vertical + generated app exposes the SAME `/metrics` surface at ~0 LOC.

      import Samen.Web.Router

      scope "/" do
        pipe_through :browser
        samen_metrics_route(name: :driftwood_prometheus)
      end

  `name` is the registered name of the Prometheus reporter `Samen.Observability` starts
  when the host's `metrics_egress?` flag is on (default `:\#{otp_app}_prometheus`). The
  route self-gates: with egress OFF (the default) the reporter is not running and the
  endpoint returns `404` — no dep is required to COMPILE this line, only to serve real
  metrics (see `Samen.Web.MetricsController`).

  Options:
    * `:name`     — the reporter's registered name (REQUIRED; must match the
      `prometheus_name` `Samen.Observability` was configured with).
    * `:reporter` — the reporter module (default
      `Samen.Web.MetricsController.default_reporter/0`, i.e.
      `TelemetryMetricsPrometheus.Core`).
    * `:path`     — the route path (default `/metrics`).
  """
  defmacro samen_metrics_route(opts \\ []) do
    path = Keyword.get(opts, :path, "/metrics")
    name_ast = Keyword.fetch!(opts, :name)
    reporter_ast =
      Keyword.get(opts, :reporter, quote(do: Samen.Web.MetricsController.default_reporter()))

    quote do
      get(unquote(path), Samen.Web.MetricsController, :scrape,
        private: %{samen_metrics: %{reporter: unquote(reporter_ast), name: unquote(name_ast)}}
      )
    end
  end

  @doc """
  Mount the MCP server (ADR-043 §9): the read routes of the host's JSON:API as tools for an external agent, for the
  same API keys. One line, next to `/api/v1` and `/api/help`:

      samen_mcp_route(router: MyAppWeb.Api.Router, key_auth: MyAppWeb.Api.KeyAuthPlug)

  It is a bare `forward`, with no browser session: put it outside a scope that pipes through `:browser`. The host's own
  key plug authenticates the key, and what the key may call is what `GET /api/help` lists for it
  (`Samen.AI.Mcp.Endpoint`).

  ## Options

    * `:router`: **required**, the host's `AshJsonApi.Router`.
    * `:key_auth`: **required**, the host's key plug. There is no default: a mount without it does not compile.
    * `:path`: the mount path (default `/mcp`).
    * `:prefix` (default `"/api/v1"`) and `:help` (default `"/api/help"`): where the API and its help are mounted. They only
      shape links.
  """
  defmacro samen_mcp_route(opts \\ []) do
    __check_mcp_opts__!(opts)
    path = Keyword.get(opts, :path, "/mcp")
    plug_opts = Keyword.take(opts, [:router, :key_auth, :prefix, :help])

    quote do
      forward(unquote(path), Samen.AI.Mcp.Endpoint, unquote(plug_opts))
    end
  end

  @doc false
  # Runs when the macro expands, so a mount without a key check, or with the options of an earlier release, fails the
  # build and not a request.
  def __check_mcp_opts__!(opts) do
    keys = if Keyword.keyword?(opts), do: Keyword.keys(opts), else: []
    removed = Enum.filter([:actor_resolver, :tool_opts], &(&1 in keys))

    cond do
      removed != [] ->
        raise ArgumentError,
              "samen_mcp_route/1 no longer takes #{Enum.map_join(removed, " or ", &inspect/1)}: the tools are generated from the " <>
                "host's JSON:API. Mount it with samen_mcp_route(router: MyAppWeb.Api.Router, key_auth: MyAppWeb.Api.KeyAuthPlug) " <>
                "(docs/upgrade/from-v0.1.0.md, step D24)."

      :router not in keys or :key_auth not in keys ->
        raise ArgumentError,
              "samen_mcp_route/1 requires :router (the host's AshJsonApi.Router) and :key_auth (the plug that authenticates its " <>
                "API keys). There is no default. Got: #{inspect(opts)}"

      true ->
        :ok
    end
  end

  @doc false
  def __operator_labels__(labels, nil), do: labels

  def __operator_labels__(labels, operator_org_id),
    do: Map.put(labels, :operator_org_id, operator_org_id)

  @doc false
  def __fleet_namespace_label__(labels, nil), do: labels
  def __fleet_namespace_label__(labels, fleet_namespace), do: Map.put(labels, :fleet_namespace, fleet_namespace)

  @doc false
  def __fleet_cockpit_label__(labels, false), do: labels
  def __fleet_cockpit_label__(labels, true), do: Map.put(labels, :fleet_cockpit, true)

  @doc false
  def __records_labels__(labels, nil), do: labels

  def __records_labels__(labels, records) do
    case {records[:domain], records[:resource]} do
      {domain, resource} when is_atom(domain) and is_atom(resource) and not is_nil(domain) and not is_nil(resource) ->
        Map.merge(labels, %{records_domain: domain, records_resource: resource})

      _ ->
        raise ArgumentError, "samen_operator_routes records: needs both keys, [domain: MyApp.Vertical, resource: MyApp.Vertical.Record]"
    end
  end

  @doc false
  # The help portal and the survey answer page are for people with no session: they have no operator version, so a router that
  # asks for one does not compile (an operator reads a customer's help desk through the `:support` mount).
  def __refuse_public_on_operator__!(kind, opts) when kind in [:kb, :csat] do
    if Keyword.get(opts, :plane, :tenant) == :operator do
      raise ArgumentError, "samen_module_routes #{inspect(kind)} is a public page and has no operator plane; leave out `plane: :operator`"
    end

    :ok
  end

  def __refuse_public_on_operator__!(_kind, _opts), do: :ok

  @doc false
  def __plane__(opts) do
    case Keyword.get(opts, :plane, :tenant) do
      :operator ->
        Samen.Web.Plane.operator(
          Keyword.get(opts, :operator_id, "operator"),
          Keyword.get(opts, :target_org_id),
          Keyword.get(opts, :session_id)
        )

      _ ->
        Samen.Web.Plane.tenant()
    end
  end

  @doc false
  def __routes__(:crm, path) do
    [
      {"#{path}/companies", Samen.Web.CRM.CompaniesLive},
      {"#{path}/companies/:id", Samen.Web.CRM.CompanyLive},
      {"#{path}/contacts", Samen.Web.CRM.ContactsLive},
      {"#{path}/contacts/:id", Samen.Web.CRM.ContactLive},
      {"#{path}/gallery", Samen.Web.CRM.ContactsGalleryLive},
      {"#{path}/pipeline", Samen.Web.CRM.PipelineLive},
      {"#{path}/calendar", Samen.Web.CRM.CalendarLive},
      {"#{path}/dashboard", Samen.Web.CRM.DashboardLive},
      # T74 §I1 — the two-way email-sync connect seam + its HONEST empty state.
      {"#{path}/mailbox", Samen.Web.CRM.MailboxLive},
      # T85 §I2 — the tenant-plane CRM Sequences surface over the Outreach scope
      # (enroll + sequence/enrollment lists + honest per-step send status; a keyless
      # step renders :blocked, never a fabricated "delivered").
      {"#{path}/sequences", Samen.Web.CRM.SequencesLive}
    ]
  end

  def __routes__(:billing, path) do
    [
      {"#{path}", Samen.Web.Billing.OverviewLive},
      {"#{path}/invoices", Samen.Web.Billing.InvoicesLive},
      {"#{path}/dunning", Samen.Web.Billing.DunningLive},
      {"#{path}/plans", Samen.Web.Billing.PlansLive},
      # T163 / ADR-051 P4 — the tenant usage panel: the derived usage tallies, quantities
      # only (never a local price, D2). Inherited by every `samen_module_routes(:billing, ...)`
      # host with no host change.
      {"#{path}/usage", Samen.Web.Billing.UsageLive},
      # B10/T26 — the billing SETTINGS page: plan picker + T23 hosted payment-method
      # portal + T22 invoice history when `Samen.Billing.Provider.configured?/1` is
      # true, the honest "bring your billing" empty state when false. Inherited by
      # every host that already calls `samen_module_routes(:billing, ...)` — zero
      # template/gen.app changes needed (ADR-038 §3.5 B10).
      {"#{path}/settings", Samen.Web.Billing.SettingsLive}
    ]
  end

  def __routes__(:support, path) do
    [
      {"#{path}", Samen.Web.Support.TicketsLive},
      {"#{path}/tickets/:id", Samen.Web.Support.TicketLive},
      # T78 (spec §I5) — the agent-facing KB surface (browse/author articles, list +
      # edit-modal — the `Samen.Web.Flags.SettingsLive` single-page shape). Reads
      # the host's CMS namespace via the `:kb_namespace` mount label (the
      # `flags_namespace`/`crm_namespace` sibling-mount seam); the honest "KB not
      # adopted" empty state renders when a host hasn't wired the label.
      {"#{path}/kb", Samen.Web.Support.KbLive}
    ]
  end

  # T78 (spec §I5) — the UNAUTHENTICATED tenant-portal route table: KB browse +
  # search (self-serve deflection) + a draft-ticket form that surfaces matching
  # articles BEFORE submit. Mounted DIRECTLY at the host's CMS namespace (no
  # Support needed — the portal never touches `Ticket`). A host wires this in a
  # PUBLIC router scope (no auth pipeline/on_mount), the same posture as
  # `samen_auth_routes` — never `samen_operator_routes`'s auth-gated one:
  #
  #     scope "/", DriftwoodWeb do
  #       pipe_through :browser
  #       samen_module_routes :kb, Samen.Scopes.Cms, repo: Driftwood.Repo, path: "/portal"
  #     end
  def __routes__(:kb, path) do
    [
      {"#{path}/:org", Samen.Web.Support.PortalKbLive}
    ]
  end

  # T79 (spec §I6) — the UNAUTHENTICATED CSAT survey-response route table:
  # a single-use tokenized link (`GET /support/csat/:token`) mounted DIRECTLY
  # at the host's Support namespace (the token match IS the entire
  # authorization surface — org/ticket are derived FROM it, never a URL/
  # session org param). Mounted the SAME public posture as `:kb`:
  #
  #     scope "/", DriftwoodWeb do
  #       pipe_through :browser
  #       samen_module_routes :csat, Driftwood.Support, repo: Driftwood.Repo
  #     end
  def __routes__(:csat, path) do
    [
      {"#{path}/:token", Samen.Web.Support.CsatRespondLive}
    ]
  end

  # F1 / ADR-041 §3 (T43) — the Work scope route table: the task inbox (list/detail)
  # + the project list. Mirrors :support's shape (mount via `samen_module_routes
  # :work, HostNamespace, repo: ...` — there is no bespoke `samen_work_routes` macro,
  # same as :support/:crm/:billing use the generic macro, not a per-kind one).
  def __routes__(:work, path) do
    [
      {"#{path}", Samen.Web.Work.TasksLive},
      {"#{path}/tasks/:id", Samen.Web.Work.TaskLive},
      {"#{path}/projects", Samen.Web.Work.ProjectsLive},
      {"#{path}/timeline", Samen.Web.Work.TimelineLive},
      {"#{path}/tree", Samen.Web.Work.TaskTreeLive}
    ]
  end

  # ADR-011 §7 — the Marketing / outreach route table. Mounts the previously-unmounted
  # Marketing scope's surfaces: a campaigns/sequences list, a compose+send campaign page,
  # a segments/prospecting view, and a leads lens.
  def __routes__(:marketing, path) do
    [
      {"#{path}/campaigns", Samen.Web.Marketing.CampaignsLive},
      {"#{path}/campaigns/:id", Samen.Web.Marketing.CampaignLive},
      {"#{path}/segments", Samen.Web.Marketing.SegmentsLive},
      {"#{path}/leads", Samen.Web.Marketing.LeadsLive}
    ]
  end

  # ADR-012 §6.3 — the flagship chat route table: the inbox + the realtime room.
  def __routes__(:chat, path) do
    [
      {"#{path}", Samen.Web.Chat.ThreadsLive},
      {"#{path}/:id", Samen.Web.Chat.ThreadLive}
    ]
  end

  # WS-A A4 (ADR-016 §4) — the notifications inbox + settings route table.
  def __routes__(:notifications, path) do
    [
      {"#{path}", Samen.Web.Notifications.InboxLive},
      {"#{path}/settings", Samen.Web.Notifications.PreferencesLive}
    ]
  end

  # WS-B B6 (ADR-020 §2 / design G6 §3.5) — the tenant flag-admin route table.
  def __routes__(:flags, path) do
    [
      {"#{path}", Samen.Web.Flags.SettingsLive}
    ]
  end

  # WS-E E2.1 (ADR-026) — the files surface route table: upload+list + preview.
  # The byte-serve route (/files/:id/bytes → BytesController) is mounted separately
  # in `samen_files_routes/3` (it is a controller route, not a LiveView).
  def __routes__(:files, path) do
    [
      {"#{path}", Samen.Web.Files.UploadLive},
      {"#{path}/:id", Samen.Web.Files.PreviewLive}
    ]
  end

  # WS-E E3.4 (ADR-028) — the CSV surface route table: the import LiveView.
  # The export download (/csv/export/:resource → ExportController) is mounted
  # separately in `samen_csv_routes/3` (a controller route, not a LiveView).
  def __routes__(:csv, path) do
    [
      {"#{path}/import/:resource", Samen.Web.Csv.ImportLive}
    ]
  end

  # ADR-056 — the generic record screen route table (the POST fallback is a controller route in `samen_records_routes/3`).
  def __routes__(:records, path) do
    [
      {"#{path}", Samen.Web.Records.IndexLive}
    ]
  end

  # WS-E E4.3 (ADR-027) — the ⌘K search surface route table: the one search page.
  def __routes__(:search, path) do
    [
      {"#{path}", Samen.Web.Search.SearchLive}
    ]
  end

  # WS-E E5 (ADR-029) — the self-serve settings route table: profile (the index),
  # API keys, and the read-only security view. Three surfaces, one macro mount.
  def __routes__(:settings, path) do
    [
      {"#{path}", Samen.Web.Settings.ProfileLive},
      {"#{path}/profile", Samen.Web.Settings.ProfileLive},
      {"#{path}/api-keys", Samen.Web.Settings.ApiKeysLive},
      {"#{path}/security", Samen.Web.Settings.SecurityLive},
      # The people of the organisation, their roles, and removing one (writes are plain POSTs: `MembersController`).
      {"#{path}/members", Samen.Web.Settings.MembersLive},
      {"#{path}/invitations", Samen.Web.Settings.InvitationsLive},
      # Export and erasure of what the organisation holds about a person (writes are plain POSTs: `PrivacyController`). The
      # static path stands before its `:id` sibling.
      # What somebody says about the app, to whoever runs it (the write is a plain POST: `FeedbackController`).
      {"#{path}/feedback", Samen.Web.Settings.FeedbackLive},
      {"#{path}/privacy", Samen.Web.Settings.PrivacyLive},
      {"#{path}/privacy/erasures", Samen.Web.Settings.PrivacyErasuresLive},
      {"#{path}/privacy/data-map", Samen.Web.Settings.DataMapLive},
      {"#{path}/privacy/:id", Samen.Web.Settings.PrivacyRecordLive},
      # PP-13 — the tenant reveal-APPROVER surface (its OWN LiveView, NOT SecurityLive —
      # SecurityLive is pinned read-only by RP-ST-4). An org admin approves/denies the
      # PENDING operator reveal-requests for their org, completing the
      # request → approve → unmask lifecycle. Inherited by every host that already mounts
      # `samen_settings_routes` at ≈0 authored LOC.
      {"#{path}/reveal-approvals", Samen.Web.Settings.RevealApprovalsLive},
      # ADR-052 P3 — the TENANT replay list + player: an admin-class member of the SAME org
      # watches its own org's recorded sessions (`Samen.Web.Replay.Access`), every referenced
      # field resolved on the tenant plane now. Behind the same `TenantAuthz` on_mount as every
      # settings surface; inherited at ≈0 authored LOC by every host mounting this macro.
      {"#{path}/replays", Samen.Web.Replay.IndexLive},
      {"#{path}/replays/:id", Samen.Web.Replay.PlayerLive}
    ]
  end

  # ADR-061 §6 — the workflows: the list, the one editor, the runs and the decisions that wait.
  def __routes__(:automation, path) do
    [
      {"#{path}", Samen.Web.Automation.BuilderLive},
      {"#{path}/new", Samen.Web.Automation.EditorLive},
      {"#{path}/edit/:id", Samen.Web.Automation.EditorLive},
      {"#{path}/runs", Samen.Web.Automation.RunsLive},
      {"#{path}/runs/:id", Samen.Web.Automation.RunLive},
      {"#{path}/decisions", Samen.Web.Automation.DecisionsLive}
    ]
  end

  # T155 (ADR-043 §5.3) — the tenant-plane AI UI kit route table: the five reusable AI
  # surfaces under one mount. Verbs is the index; the rest hang off sub-paths.
  def __routes__(:ai, path) do
    [
      {"#{path}", Samen.Web.AI.VerbsLive},
      {"#{path}/search", Samen.Web.AI.SearchLive},
      {"#{path}/crm", Samen.Web.AI.CrmLive},
      {"#{path}/analytics", Samen.Web.AI.AnalyticsLive},
      {"#{path}/support", Samen.Web.AI.SupportDraftLive},
      # ADR-047 A5 — the tenant-plane AGENT RUN surfaces (list + detail: transcript,
      # bounded turn log, cancel, and the approve/reject decision card for a run parked
      # `:awaiting_approval`). Framework-side, so a vertical mounting `samen_ai_routes`
      # inherits them at 0 authored LOC (A6's ≈0-LOC adoption proof). Declaration order
      # matters: the STATIC list path is declared before its dynamic `:id` sibling, the
      # same rule the operator family's resolve routes follow.
      {"#{path}/agents", Samen.Web.AI.AgentLive},
      {"#{path}/agents/:id", Samen.Web.AI.AgentLive}
    ]
  end

  defp default_path(:crm), do: "/crm"
  defp default_path(:billing), do: "/billing"
  defp default_path(:support), do: "/support"
  defp default_path(:work), do: "/work"
  defp default_path(:marketing), do: "/marketing"
  defp default_path(:chat), do: "/chat"
  defp default_path(:notifications), do: "/notifications"
  defp default_path(:flags), do: "/flags"
  defp default_path(:search), do: "/search"
  defp default_path(:settings), do: "/settings"
  defp default_path(:automation), do: "/automation"
  defp default_path(:ai), do: "/ai"
  # T78 (spec §I5) — the unauthenticated tenant-portal path.
  defp default_path(:kb), do: "/portal"
  # T79 (spec §I6) — the unauthenticated CSAT survey-response path.
  defp default_path(:csat), do: "/support/csat"

  defp session_name(kind, path) do
    :"samen_#{kind}_#{path |> String.replace(~r/[^a-zA-Z0-9]/, "_") |> String.trim("_")}"
  end
end
