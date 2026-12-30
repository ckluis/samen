# PawChart test helper — mirrors demo/driftwood setup: fresh KMS key store per run,
# DB lifecycle, Oban, SQL sandbox.

alias PawChart.Repo

kms_key_dir =
  Path.join(System.tmp_dir!(), "pawchart_keystore_test_#{System.system_time(:nanosecond)}")

File.rm_rf!(kms_key_dir)
Application.put_env(:samen_core, :kms_key_dir, kms_key_dir)
System.at_exit(fn _ -> File.rm_rf!(kms_key_dir) end)

:ok = Samen.TestDb.reset!(Repo.config())

{:ok, _} = Repo.start_link()
Ecto.Migrator.run(Repo, :up, all: true)

# The `aud_event` migration creates only the FIXED launch-month (July 2026) partition; the daily
# `Samen.AuditEvent.PartitionManager` Oban job that rolls partitions forward in production never
# runs under the test harness. Ensure a partition for EVERY month from the launch month through two
# months ahead, as a production database has one for every month since launch: with only the
# current months, a test row stamped a day in the past failed on the 1st of each month (idempotent).
Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(Repo, Date.utc_today(), 2)

{:ok, _} = Oban.start_link(Application.fetch_env!(:samen_core, Oban))

# The suite with the second lock on (ADR-066): SAMEN_ROW_SECURITY=1
if System.get_env("SAMEN_ROW_SECURITY") == "1", do: Samen.RowSecurity.TestRows.on!(Repo)

Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)

ExUnit.start()
