# PawChart ci.sh bootstrap (run under MIX_ENV=test): recreate + migrate the
# pawchart_test DB so the standalone verifier tasks (which query the LIVE DB) have a
# fully-migrated schema. Idempotent.
#
# It registers the one reviewed non_pii! column pii_classify asks for: the sender address of an outreach template
# (`PawChart.NonPiiSetup`). Every person's value on PawChart is vault-routed by declaration.

alias PawChart.Repo

kms_key_dir =
  Path.join(System.tmp_dir!(), "pawchart_keystore_ci_#{System.system_time(:nanosecond)}")

File.rm_rf!(kms_key_dir)
Application.put_env(:samen_core, :kms_key_dir, kms_key_dir)

:ok = Samen.TestDb.reset!(Repo.config())

{:ok, _} = Repo.start_link()
Ecto.Migrator.run(Repo, :up, all: true)

:ok = PawChart.NonPiiSetup.register_all()

IO.puts("pawchart ci bootstrap: DB migrated + non_pii! registered")
