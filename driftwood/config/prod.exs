import Config

# Driftwood — production COMPILE-TIME config (ADR-045 §2.1). `config/config.exs` ends with
# `import_config "#{config_env()}.exs"`, so a MIX_ENV=prod build (a release, or
# `Config.Reader.read!(env: :prod)`) imports THIS file. Without it a prod config load ABORTS on
# the missing `prod.exs`. SECRETS are read fail-closed at BOOT in a `config/runtime.exs` (ADR-024,
# the --deploy layer); this file carries only compile-time prod POSTURE.

# Quieter prod logging (dev is :info already; keep prod at :info).
config :logger, level: :info

# ARCH-11 — the session cookie carries the `Secure` attribute in prod (read at compile time by the
# endpoint's `@session_options`); dev/test run over plain http and keep it off.
config :driftwood, secure_session_cookie: true

# --- tenant-auth gate: ARMED IN PROD (ADR-045 §2, V-F1 Option A) ----------------------------
# Already set (and load-bearing) in `config/config.exs` via `auth_required?: config_env() ==
# :prod`, evaluated BEFORE this import — the gate is ARMED by the time this file loads. Re-stated
# so the prod posture is legible in one place and cannot silently drift to disarmed: a prod host
# that reaches boot DISARMED refuses to start (`Samen.Web.TenantGate.assert_prod_armed!/1`, wired
# in `driftwood/lib/driftwood/application.ex`).
config :driftwood, auth_required?: true

# --- KMS keystore posture (ADR-045 §4.2, O5) ------------------------------------------------
# A production build keeps its master key in a directory you configure, and refuses to start without it. Set
# SAMEN_KMS_KEY_DIR (or `config :samen_core, :kms_key_dir`) to an absolute path on durable storage (a mounted
# volume in a container), owned by the user the app runs as, mode 0700, and create the key once:
# `MIX_ENV=prod mix samen.kms.create_master_key --dir /path`. Back up `master.key` together with `subjects/` and the
# database. `Samen.Kms.assert_prod_adapter_ready!/0` (wired in `driftwood/lib/driftwood/application.ex`)
# checks the directory at boot. A deployment on a managed keystore instead adds to `config/runtime.exs` a selection of a
# real KMS you operate (see the generated deploy runbook for the pattern).
