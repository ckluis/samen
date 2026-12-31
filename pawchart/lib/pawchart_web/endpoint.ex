defmodule PawChartWeb.Endpoint do
  @moduledoc """
  The PawChart Phoenix Endpoint — serves the tenant + operator LiveView planes over
  localhost. Mirrors Driftwood's pattern (T5.3 / ADR-009).

  Serves on port 4032 (dev). The inherited CRM/Billing/Support pages come from
  `samen_web` (mounted via `samen_module_routes/3` in `PawChartWeb.Router`); the
  clinical vertical pages are PawChart-local.

  The live_view signing salt is a LOCAL DEV/DOGFOOD constant; the secret_key_base is a fixed local value in dev
  and test, and a production build reads SECRET_KEY_BASE (config/runtime.exs).
  """
  use Phoenix.Endpoint, otp_app: :pawchart

  @session_options [
    store: :cookie,
    key: "_pawchart_key",
    signing_salt: "pawchart_sess_salt",
    same_site: "Lax",
    # ARCH-11 — `secure` in prod only (set by config/prod.exs; dev/test are plain http).
    secure: Application.compile_env(:pawchart, :secure_session_cookie, false)
  ]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]])

  # ADR-009 + ADR-042 C3: serve the samen_web UI kit stylesheet AND the vendored Phoenix
  # LiveView JS client at `/assets/*`, all from dependency priv (same files as Driftwood —
  # zero duplication). Framework bundles come from the deps' OWN priv so client/server
  # versions cannot skew; each clause is a scoped `only:` allowlist (no dir-wide exposure).
  plug(Plug.Static, at: "/assets", from: {:phoenix, "priv/static"}, only: ~w(phoenix.min.js))

  plug(Plug.Static,
    at: "/assets",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.min.js)
  )

  plug(Plug.Static,
    at: "/assets",
    from: {:samen_web, "priv/static/assets"},
    only: ~w(samen_ui.css app.js fonts)
  )

  plug(Plug.RequestId)
  # a request with the secret of a mailed link in its path gets no line in the log
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {Samen.Web.RequestLog, :level, []})

  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    # ADR-044 (T82 fix round): required for POST /fleet/directive's signature
    # verification (Samen.Web.Fleet.Ingress needs the EXACT signed bytes,
    # which Plug.Parsers otherwise discards after decoding). Same body_reader
    # every samen_webhook_routes/1 host wires; harmless for every other route.
    body_reader: {Samen.Web.Webhook.RawBodyReader, :read_body, []}
  )

  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(PawChartWeb.Router)
end
