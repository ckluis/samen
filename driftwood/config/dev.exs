import Config

config :driftwood, Driftwood.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "driftwood_dev"

# In dev the Endpoint actually serves HTTP (boot + curl dogfood evidence, T5.3 clause (d)).
config :driftwood, DriftwoodWeb.Endpoint,
  server: true,
  # A fixed local value; a production build reads SECRET_KEY_BASE in config/runtime.exs.
  secret_key_base: "driftwood_local_dogfood_secret_key_base_at_least_64_bytes_long_000000000000"

# Local dev KMS key store (file-backed). Real deploy uses AWS KMS (OPERATOR TODO).
config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)

config :driftwood, Driftwood.Repo, log: false
config :logger, level: :info

# ADR-052 §2.4 — session replay capture is ON in DEV only (demo it at /settings/replays and
# /operator/replays/:org_id), for the orgs whose `samen.replay` flag allows them: `mix
# driftwood.seed` seeds that flag for the Blue Ridge Logistics org. The flag is read from this
# host's Primitives FeatureFlag rows (`flag_opts:` scopes the loader to replay only), and ONLY
# from the operator org's rows (`owner_org_id:` = `:operator_org_id` in config.exs): the flag is
# a platform flag, so a tenant's own `samen.replay` row decides nothing (ADR-052 §2.4.1 item 7).
# prod.exs and test.exs never set `replay:` — capture stays off there. Retention (14 days)
# runs in every env that mounts the replay tables, capture on or off.
config :driftwood, Samen.Observability,
  replay: [
    flag_opts: [
      flag_module: Samen.Scopes.Primitives.FeatureFlag,
      owner_org_id: "0f000000-0000-4000-8000-0000000000aa"
    ]
  ]

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# in production a web app's config/runtime.exs derives the key from SECRET_KEY_BASE, and a headless app has none.
config :ash, keyset_signing_secret: "driftwood_local_dogfood_keyset_signing_secret_at_least_32_bytes"
