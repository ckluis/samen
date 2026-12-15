import Config

config :demo, Demo.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "demo_test" <> System.get_env("SAMEN_TEST_DB_SUFFIX", ""),
  pool: Ecto.Adapters.SQL.Sandbox,
  # pool_size 20 + queue slack (mirrors samen_core config/test.exs, WS-B B9 gate F1 /
  # WS-F4 QA): the dogfood + verifier suite opens concurrent checkouts (incl. direct
  # Postgrex connections outside the sandbox for the parity DDL sweeps); the default 4s
  # queue timeout could hit checkout pressure under an unlucky seed. Headroom kills the
  # flake — not a correctness change.
  pool_size: 20,
  queue_target: 200,
  queue_interval: 2_000

config :logger, level: :warning

config :demo, start_repo?: false

# In test: manual mode (job rows visible but not auto-executed) + no plugins
# (cron/pruner don't run in test). This overrides the shared Oban config.
config :samen_core, Oban, testing: :manual, plugins: false

# NOTE (Gate-1 F3): the catalog_parity_allow_list moved to config/config.exs
# (shared) so `bash demo/ci.sh` is green in every env, not only :test.

# The MCP parity guard reads a tool under Ash's authorization alone (`Samen.AI.Mcp.Call.run_ash_alone_for_test/5`);
# the entry answers the fixed refusal in every other configuration.
config :samen_core, :mcp_ash_alone_for_test, true

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# production has no key unless config/runtime.exs sets one.
config :ash, keyset_signing_secret: "demo_local_dogfood_keyset_signing_secret_at_least_32_bytes"

# A test reads the mail a request sent right after the request: the auth mail is sent inline here (production sends it
# after the answer, off the request: `Samen.Delivery.AuthMailer.dispatch_later/3`).
config :samen_core, Samen.Delivery.AuthMailer, async: false
