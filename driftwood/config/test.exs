import Config

config :driftwood, Driftwood.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "driftwood_test" <> System.get_env("SAMEN_TEST_DB_SUFFIX", ""),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :logger, level: :warning

config :driftwood, start_repo?: false

# The Endpoint's secret_key_base is a fixed local value; a production build reads SECRET_KEY_BASE in config/runtime.exs.
config :driftwood, DriftwoodWeb.Endpoint, secret_key_base: "driftwood_local_dogfood_secret_key_base_at_least_64_bytes_long_000000000000"

# T5.4 crypto-shred game-day: pin the FileBacked KMS keystore to a fixed directory
# when `DRIFTWOOD_KMS_KEY_DIR` is exported. The game-day driver seeds+shreds a real
# driver in ONE process, then shells out to `mix samen.verify.no_plaintext_pii
# --subject … --tiers all` as a SEPARATE process (the real auditor CLI contract).
# Both must read the SAME wrapped-DEK/tombstone store or the oracle's KMS
# attestation would see a fresh (never-keyed) store and mis-report :absent. Exporting
# this env var makes both processes share the store. Unset in the ordinary test
# suite → the test_helper's per-run temp keystore is used unchanged.
if dir = System.get_env("DRIFTWOOD_KMS_KEY_DIR") do
  config :samen_core, :kms_key_dir, dir
end

# In test: manual Oban (job rows visible but not auto-executed) + no plugins.
config :samen_core, Oban, testing: :manual, plugins: false

# ADR-047 A6 — the agent write proposal opens its E3 approval INSIDE the turn transaction
# (the same-transaction contract A2/A4 shipped: the approval exists iff the turn committed).
# Ash warns, per notification it cannot dispatch from inside a transaction, that it was
# "missed" — advisory observability, not a failure, and driftwood's suite compiles with
# `--warnings-as-errors`. `samen_core` already takes this exact setting for the same code
# path (`samen_core/config/config.exs`); dependency config is not inherited by a host, so the
# host takes it too. TEST env only — dev/prod keep Ash's default warning.
config :ash, :missed_notifications, :ignore

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# in production a web app's config/runtime.exs derives the key from SECRET_KEY_BASE, and a headless app has none.
config :ash, keyset_signing_secret: "driftwood_local_dogfood_keyset_signing_secret_at_least_32_bytes"

# A test reads the mail a request sent right after the request: the auth mail is sent inline here (production sends it
# after the answer, off the request: `Samen.Delivery.AuthMailer.dispatch_later/3`).
config :samen_core, Samen.Delivery.AuthMailer, async: false

# The MCP parity guard reads a tool under Ash's authorization alone (`Samen.AI.Mcp.Call.run_ash_alone_for_test/5`);
# the entry answers the fixed refusal in every other configuration.
config :samen_core, :mcp_ash_alone_for_test, true
