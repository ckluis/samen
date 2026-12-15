# Fresh, per-run FileBacked KMS key store (mirrors samen_core/demo/driftwood/pawchart
# test_helpers). Without this, every samen_web `mix test` run writes subject key
# subdirs into the SHARED `$TMPDIR/samen_core_keystore` (the `Samen.Kms.FileBacked`
# default), accumulating per-subject dirs across runs until that directory hits the
# filesystem's directory link-count ceiling and every vault op fails with
# `{:error, :decrypt_failed}`. Pointing `:samen_core, :kms_key_dir` at a per-run temp
# dir keeps the shared keystore untouched and cleans up on exit. (Test infra only —
# the FileBacked adapter and vault runtime are unchanged; the masking/vault suites
# still write+read+decrypt subject keys, just inside this isolated dir.)
kms_key_dir =
  Path.join(System.tmp_dir!(), "samen_web_keystore_test_#{System.system_time(:nanosecond)}")

File.rm_rf!(kms_key_dir)
Application.put_env(:samen_core, :kms_key_dir, kms_key_dir)
System.at_exit(fn _ -> File.rm_rf!(kms_key_dir) end)

ExUnit.start()

# Start the scratch repo for the render tests. `mix samen_web.test_setup` (run by the test
# alias) has already created + migrated samen_web_test; it may also have left the repo
# started in the same VM, so tolerate `already_started`.
case Samen.WebTest.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

# ADR-055: this host goes through the same boot door as every generated app (its kernel delegate migration ran in the setup)
:ok = Samen.Schema.Status.boot_check!(Samen.WebTest.Repo)

Ecto.Adapters.SQL.Sandbox.mode(Samen.WebTest.Repo, :manual)

# T41 (ADR-039 §7): the `Samen.WebTest.Automation.Escalation` AshOban due-scan
# trigger needs a running default-named `Oban` instance to insert/drain against
# (readiness_test.exs's red path already proves the "not running" failure mode
# with its OWN isolated named instance; this is the shared default-named one
# every other AshOban-triggered resource in this test suite will use). The
# `:samen_core, Oban` config (repo/queues/plugins/testing) is already wired in
# config/config.exs + config/test.exs — mirrors samen_core/test/test_helper.exs's
# own `Oban.start_link/1` call verbatim.
case Oban.start_link(Application.fetch_env!(:samen_core, Oban)) do
  {:ok, _pid} -> :ok
  {:error, {:already_started, _pid}} -> :ok
end

# B-SEC (S5) — the LiveView-driving tenant-authz red-path suite needs a real endpoint.
# `server: false`, so this starts the endpoint's supervision tree (config, pubsub-less)
# without binding a port.
case Samen.WebTest.SecurityEndpoint.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

# The signed-in landing proofs (`home_landing_test.exs`) drive their own router + endpoint, started the same way.
case Samen.WebTest.HomeEndpoint.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

# The account-footer and dead-link proofs drive these two endpoints (`account_footer_test.exs`, `no_dead_links_test.exs`).
# The generated app's `/menu` page, from the generator's own template (module `Samen.WebTest` -> `Samen.WebTestWeb.HomeLive`),
# compiled here so the route table's `live("/menu", ...)` has a real page behind it.
Code.compile_string(
  Samen.Gen.App.render(Samen.Gen.Templates.home_live_ex(), %{
    "module" => "Samen.WebTest",
    "otp_app" => to_string(Samen.WebTest.SecurityHost.otp_app()),
    "menu_nav_items" => ~s(                <.nav_item label="Files" href={"/files?org=\#{@org_q}"} />)
  })
)

for endpoint <- [
      Samen.WebTest.AccountFooterEndpoint,
      Samen.WebTest.AccountFooterSubsetEndpoint,
      Samen.WebTest.AccountFooterPrefixEndpoint
    ] do
  case endpoint.start_link() do
    {:ok, _} -> :ok
    {:error, {:already_started, _}} -> :ok
  end
end

# ARCH-13: the PubSub behind `SecurityEndpoint.broadcast/3` / `subscribe/1` — session-revocation
# tests subscribe to a session's live_socket_id exactly as a connected LiveView socket does.
case Phoenix.PubSub.Supervisor.start_link(name: Samen.WebTest.PubSub) do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end
