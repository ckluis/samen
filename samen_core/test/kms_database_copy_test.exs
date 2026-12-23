defmodule Samen.KmsDatabaseCopyTest do
  @moduledoc """
  The managed key store (ADR-057) keeps wrapped keys in the database, so a copy of the database is a copy of the keys. Physical:
  every copy is made with `CREATE DATABASE ... TEMPLATE`. `LiveRepo` is the database in use, `CopyRepo` a copy taken earlier.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/database_backed.ex
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Samen.{Erasure, Kms, Vault}
  alias Samen.Kms.{Binding, DatabaseBacked, Reconcile}
  alias Samen.NoPlaintextPii.Context
  alias Samen.NoPlaintextPii.Tiers.PostShred.BackupPitr
  alias SamenCore.Support.FakeWrapper

  defmodule LiveRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  defmodule CopyRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  setup_all do
    config = Keyword.take(SamenCore.TestRepo.config(), [:hostname, :port, :username, :password, :database, :socket_dir, :socket])
    template = config[:database] <> "_scratch_copybase_1"
    cfg = Keyword.put(config, :database, template)
    :ok = Samen.TestDb.reset!(cfg)
    start_repo!(LiveRepo, config, template)
    Samen.SchemaScratch.migrate(LiveRepo, Path.expand("../priv/test_repo/migrations", __DIR__))
    stop_repo(LiveRepo)
    on_exit(fn -> Samen.TestDb.drop!(cfg) end)
    {:ok, config: config, template: template}
  end

  setup %{config: config, template: template} do
    n = System.unique_integer([:positive])
    live = "#{config[:database]}_scratch_mlive_#{n}"
    copy = "#{config[:database]}_scratch_mcopy_#{n}"
    copy_db!(config, template, live)
    start_repo!(LiveRepo, config, live)
    start_supervised!({FakeWrapper, ["k1"]})

    saved = Map.new([:vault_repo, :kms_adapter, :kms_wrapper], &{&1, Application.get_env(:samen_core, &1)})
    use_managed(LiveRepo)

    on_exit(fn ->
      for {k, v} <- saved, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      for repo <- [LiveRepo, CopyRepo], do: Binding.reset(repo)
      for repo <- [LiveRepo, CopyRepo], do: stop_repo(repo)
      for db <- [live, copy], do: Samen.TestDb.drop!(Keyword.put(config, :database, db))
    end)

    {:ok, live: live, copy: copy}
  end

  defp use_managed(repo) do
    Application.put_env(:samen_core, :vault_repo, repo)
    Application.put_env(:samen_core, :kms_adapter, DatabaseBacked)
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)
  end

  defp copy_db!(config, from, to) do
    :ok = Samen.TestDb.drop!(Keyword.put(config, :database, to))
    {:ok, admin} = Postgrex.start_link(Keyword.put(config, :database, "postgres"))
    Postgrex.query!(admin, ~s(CREATE DATABASE "#{to}" TEMPLATE "#{from}"), [], timeout: 60_000)
    GenServer.stop(admin)
  end

  defp start_repo!(repo, config, db) do
    Application.put_env(:samen_core, repo, Keyword.merge(config, database: db, pool_size: 3, log: false))
    {:ok, _} = repo.start_link()
  end

  defp stop_repo(repo) do
    if pid = Process.whereis(repo), do: Supervisor.stop(pid)
  catch
    :exit, _ -> :ok
  end

  # a copy of the live database as it is now, opened as `CopyRepo`
  defp copy!(%{config: config, live: live, copy: copy}) do
    stop_repo(CopyRepo)
    stop_repo(LiveRepo)
    copy_db!(config, live, copy)
    start_repo!(LiveRepo, config, live)
    start_repo!(CopyRepo, config, copy)
  end

  defp person(name) do
    id = "#{name}-#{System.unique_integer([:positive])}"
    {:ok, _} = Vault.store_field(id, :pii_email, :emails, id <> "@example.test", LiveRepo)
    id
  end

  defp erase!(id, repo \\ LiveRepo), do: {:ok, _} = Erasure.shred(id, repo: repo)

  # the findings of the backup check for `id` over the live database and one copy, by the database they are about
  defp oracle(id) do
    for f <- BackupPitr.check(%Context{repo: LiveRepo, subject_id: id, pitr_repos: [CopyRepo], resources: [], vault_routed: MapSet.new(), non_pii_exempt: MapSet.new(), deps: []}), f.subject != "kms_store_backups", into: %{}, do: {f.subject, f}
  end

  describe "the destruction oracle over a copy of the database" do
    test "a copy made before the erasure still holds the person's key; one made after it does not", ctx do
      ada = person("ada")
      bob = person("bob")
      copy!(ctx)
      erase!(ada)

      # the live store says that the key is destroyed, and that is true of the live database only
      assert {:error, :shredded} = DatabaseBacked.unwrap(ada)
      assert %{"live" => %{severity: :pass}, "pitr_snapshot_1" => %{severity: :violation, detail: detail}} = oracle(ada)
      assert detail =~ "this copy still holds the subject's wrapped key"
      assert {:leaks, [_]} = Vault.scan_pitr_key_absent(ada, CopyRepo)

      copy!(ctx)
      assert %{"live" => %{severity: :pass}, "pitr_snapshot_1" => %{severity: :pass, detail: detail}} = oracle(ada)
      refute detail =~ "a restore brings back ciphertext, never the key"
      assert detail =~ "it holds no wrapped key of this person"

      # a person whose key is there is a finding in both
      assert %{"live" => %{severity: :violation}, "pitr_snapshot_1" => %{severity: :violation}} = oracle(bob)
    end

    test "a copy from before the app had the store holds no key, and one that cannot be asked proves nothing", ctx do
      ada = person("ada")
      erase!(ada)
      copy!(ctx)
      assert {:ok, false} = DatabaseBacked.key_in_copy(CopyRepo, ada)
      CopyRepo.query!("DROP TABLE kms_subject_key")
      assert {:ok, :key_absent} = Vault.scan_pitr_key_absent(ada, CopyRepo)

      CopyRepo.query!("CREATE TABLE kms_subject_key (something text)")
      assert {:error, :unavailable} = DatabaseBacked.key_in_copy(CopyRepo, ada)
      assert {:leaks, [leak]} = Vault.scan_pitr_key_absent(ada, CopyRepo)
      assert leak =~ "cannot prove the key is absent"
    end

    test "a key store that keeps no key in the database is not asked about a copy" do
      assert Kms.ask(Samen.Kms.FileBacked, :key_in_copy, [LiveRepo, "a"], :not_asked) == :not_asked
      refute Kms.ask(DatabaseBacked, :key_in_copy, [LiveRepo, "a"], :not_asked) == :not_asked
    end
  end

  describe "keys destroyed again by a command" do
    # someone this database holds a completed erasure of, whose key is present
    defp erased_with_a_key do
      id = person("eve")

      LiveRepo.query!("UPDATE pii_vault SET state = 'shredded' WHERE subject_id = $1", [id])
      other = person("other")
      erase!(other)

      LiveRepo.query!("UPDATE era_erasure_report SET era_subject_id = $1 WHERE era_subject_id = $2", [id, other])
      id
    end

    test "are all there again when the audit event cannot be written, and the message says so" do
      id = erased_with_a_key()
      person("bob")
      assert %{reshred: [^id]} = Reconcile.report(LiveRepo)

      LiveRepo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_hidden")
      error = catch_error(Reconcile.reshred!(LiveRepo, 1, Reconcile.digest([id])))
      assert Exception.message(error) =~ "the keys of 1 subject(s) were not shredded, because the audit event could not be written; nothing was changed"
      assert {:ok, _} = DatabaseBacked.unwrap(id)

      LiveRepo.query!("ALTER TABLE aud_chain_hidden RENAME TO aud_chain")
      assert {:ok, %{count: 1}} = Reconcile.reshred!(LiveRepo, 1, Reconcile.digest([id]))
      assert {:error, :shredded} = DatabaseBacked.unwrap(id)
    end
  end
end
