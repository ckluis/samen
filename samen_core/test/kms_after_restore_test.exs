defmodule Samen.KmsAfterRestoreTest do
  @moduledoc """
  A restored database backup is older than the erasures made after it was taken. The key folder is outside the database, so
  the vaulted fields of an erased person stay unreadable by themselves; everything an erasure clears IN the database (columns
  registered `non_pii!`, sign-in blind indexes, the state of the vault rows, the record of the erasure) is as it was when the
  backup was taken. `Samen.Kms.AfterRestore` finds those erasures and applies them again.

  Physical: every test copies real databases (`CREATE DATABASE ... TEMPLATE`). `LiveRepo` is the database in use, in which
  people are erased after the backup; `RestoredRepo` is the copy taken before.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/after_restore.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/erasure_list.ex
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure
  alias Samen.Kms.AfterRestore
  alias Samen.Kms.ErasureList
  alias Samen.Kms.FileBacked
  alias Samen.Kms.Reconcile
  alias Samen.Masked
  alias Samen.Reveal.Grants
  alias Samen.Vault
  alias Samen.Vault.VaultRow

  defmodule LiveRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  defmodule RestoredRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  @repo SamenCore.TestRepo
  @base_dir Path.join(Mix.Project.build_path(), "kms_after_restore_test")
  @url_var "SAMEN_ERASURES_DATABASE_URL"
  @note "allergic to penicillin"

  setup_all do
    config = Keyword.take(@repo.config(), [:hostname, :port, :username, :password, :database, :socket_dir, :socket])
    template = config[:database] <> "_scratch_restbase_1"
    cfg = Keyword.put(config, :database, template)
    :ok = Samen.TestDb.reset!(cfg)
    File.mkdir_p!(@base_dir)
    dump = Path.join(@base_dir, "schema.sql")

    env = if config[:password] in [nil, ""], do: [], else: [{"PGPASSWORD", config[:password]}]
    conn = ["-h", config[:hostname] || "localhost", "-p", to_string(config[:port] || 5432), "-U", config[:username]]
    {out, code} = System.cmd("pg_dump", conn ++ ["-d", config[:database], "--schema-only", "--no-owner", "--no-privileges", "-f", dump], env: env, stderr_to_stdout: true)
    assert code == 0, out
    {out, code} = System.cmd("psql", conn ++ ["-q", "-d", template, "-v", "ON_ERROR_STOP=1", "-f", dump], env: env, stderr_to_stdout: true)
    assert code == 0, out

    on_exit(fn -> Samen.TestDb.drop!(cfg) end)
    {:ok, config: config, template: template}
  end

  setup %{config: config, template: template} do
    n = System.unique_integer([:positive])
    dir = Path.join(@base_dir, "keys#{n}")
    File.mkdir_p!(dir)

    saved = Map.new([:kms_key_dir, :kms_adapter, :marketing_repo, :blind_index_erasure_specs, :file_erasure_specs], &{&1, Application.get_env(:samen_core, &1)})
    Application.put_env(:samen_core, :kms_key_dir, dir)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    Application.put_env(:samen_core, :marketing_repo, LiveRepo)
    # the scratch databases have one table with a blind index, `crd_test`
    Application.put_env(:samen_core, :blind_index_erasure_specs, [%{table_name: "crd_test", bidx_column: "email_bidx", subject_column: "id"}])
    FileBacked.simulate_outage(false)
    :ok = FileBacked.init!()

    live = "#{config[:database]}_scratch_live_#{n}"
    restored = "#{config[:database]}_scratch_rest_#{n}"
    copy_db!(config, template, live)
    start_repo!(LiveRepo, config, live)
    LiveRepo.query!("CREATE TABLE crd_test (id text PRIMARY KEY, email_bidx text)")

    on_exit(fn ->
      for {k, v} <- saved, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      System.delete_env(@url_var)
      stop_repo(LiveRepo)
      stop_repo(RestoredRepo)
      for db <- [live, restored], do: Samen.TestDb.drop!(Keyword.put(config, :database, db))
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, live: live, restored: restored}
  end

  # ---- databases ------------------------------------------------------------------------------------------------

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

  # The backup is taken now: a byte copy of the live database, not yet opened.
  defp backup!(%{config: config, live: live, restored: restored}) do
    stop_repo(LiveRepo)
    copy_db!(config, live, restored)
    start_repo!(LiveRepo, config, live)
  end

  defp restore!(%{config: config, restored: restored}), do: start_repo!(RestoredRepo, config, restored)

  defp url(config, db) do
    auth = if config[:password] in [nil, ""], do: config[:username], else: "#{config[:username]}:#{config[:password]}"
    "postgres://#{auth}@#{config[:hostname] || "localhost"}:#{config[:port] || 5432}/#{db}"
  end

  # ---- people ---------------------------------------------------------------------------------------------------

  defp register_note(repo) do
    {:ok, _} =
      Samen.NonPii.register(%{table_name: "pat_patient", column_name: "pat_care_note", cleared_by: "eng:alice", reviewed_by: "eng:bob", reason: "operational note", subject_column: "pat_subject_id", repo: repo})
  end

  defp person(id, opts \\ []) do
    if Keyword.get(opts, :vault, true), do: {:ok, _} = Vault.store_field(id, :pii_email, :emails, id <> "@example.test", LiveRepo)
    now = DateTime.utc_now()

    LiveRepo.query!(
      "INSERT INTO pat_patient (pat_id, pat_org_id, pat_subject_id, pat_care_note, pat_inserted_at, pat_updated_at) VALUES ($1, $2, $3, $4, $5, $5)",
      [Ecto.UUID.bingenerate(), Ecto.UUID.bingenerate(), id, @note, now]
    )

    LiveRepo.query!("INSERT INTO crd_test (id, email_bidx) VALUES ($1, $2)", [id, "bidx-" <> id])
    id
  end

  defp id(name), do: "#{name}-#{System.unique_integer([:positive])}"

  # what the database holds about a person, in one term
  defp holds(repo, id) do
    %{rows: [[note]]} = repo.query!("SELECT pat_care_note FROM pat_patient WHERE pat_subject_id = $1", [id])
    %{rows: [[bidx]]} = repo.query!("SELECT email_bidx FROM crd_test WHERE id = $1", [id])
    %{note: note, bidx: bidx, vault: Vault.vault_state(id, repo), report: (r = Erasure.latest_report(id, repo: repo)) && r.outcome}
  end

  defp token(repo, id), do: repo.one!(from(v in VaultRow, where: v.subject_id == ^id, select: v.token))
  defp erase!(id, repo \\ LiveRepo), do: {:ok, _} = Erasure.shred(id, repo: repo)

  # alice and paul (no vaulted data) are erased after the backup, eve before it, bob never
  defp world(ctx) do
    register_note(LiveRepo)
    w = %{alice: person(id("alice")), paul: person(id("paul"), vault: false), bob: person(id("bob")), eve: person(id("eve"))}
    erase!(w.eve)
    backup!(ctx)
    erase!(w.alice)
    erase!(w.paul)
    restore!(ctx)
    w
  end

  defp io do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    push = fn kind -> fn line -> Agent.update(agent, &[{kind, line} | &1]) end end
    {%{out: push.(:out), err: push.(:err)}, fn -> agent |> Agent.get(&Enum.reverse/1) |> Enum.map_join("\n", &elem(&1, 1)) end}
  end

  defp run(task, argv, opts \\ []) do
    {io, text} = io()
    code = Reconcile.command(task, argv, io, Keyword.merge([repo: RestoredRepo, app: "acme", derive: [resources: []]], opts))
    {code, text.()}
  end

  defp consent(set), do: ["--count", to_string(length(set)), "--set", Reconcile.digest(set)]
  defp audits(repo), do: Grants.audit_for("kms:reconcile", repo: repo)

  # ---- what a restore brings back --------------------------------------------------------------------------------

  describe "a database restored to before an erasure" do
    test "keeps the vaulted field unreadable, and holds again what the erasure cleared in the database", ctx do
      %{alice: alice, bob: bob} = world(ctx)

      # cleared in the live database
      assert %{note: note, bidx: bidx, vault: :erased, report: "shredded"} = holds(LiveRepo, alice)
      refute note == @note
      refute bidx == "bidx-" <> alice

      # unreadable by itself: the key was destroyed in the key folder, which the restore does not touch
      masked = Masked.new(token(RestoredRepo, alice), :emails)
      assert {:error, :shredded} = Vault.reveal(masked, RestoredRepo, subject_id: alice)
      # positive control: the same read opens the field of a person who was not erased
      assert {:ok, _} = Vault.reveal(Masked.new(token(RestoredRepo, bob), :emails), RestoredRepo, subject_id: bob)

      # back in the clear, with no record of the erasure
      assert holds(RestoredRepo, alice) == %{note: @note, bidx: "bidx-" <> alice, vault: :live, report: nil}
    end
  end

  # ---- the command ----------------------------------------------------------------------------------------------

  describe "kms.after_restore" do
    test "applies the erasures made after the backup again, from the key store and the other database, and touches nobody else", ctx do
      %{alice: alice, paul: paul, bob: bob, eve: eve} = world(ctx)
      set = Enum.sort([alice, paul])
      before = {holds(RestoredRepo, bob), holds(RestoredRepo, eve)}
      {:ok, original} = FileBacked.attest(alice)
      System.put_env(@url_var, url(ctx.config, ctx.live))

      # without the consent: what it found and the exact line; nothing changes
      {code, text} = run(:after_restore, ["--from-database"])
      assert code == 1
      assert text =~ "key store: 1 erased subject(s) with no completed erasure in this database"
      assert text =~ "the other database: 2 erasure(s) this database does not hold"
      assert text =~ "mix acme.kms.after_restore --count 2 --set #{Reconcile.digest(set)} --from-database"
      assert holds(RestoredRepo, alice).note == @note
      assert audits(RestoredRepo) == []
      refute text =~ ctx.live

      assert {0, text} = run(:after_restore, ["--from-database" | consent(set)])
      assert text =~ "applied the erasure of 2 subject(s) again"

      assert %{vault: :erased, report: "shredded", note: note, bidx: bidx} = holds(RestoredRepo, alice)
      refute note == @note
      refute bidx == "bidx-" <> alice
      # a person with no vaulted data has no key and no tombstone: only the other database knows
      assert %{report: "absent", note: note} = holds(RestoredRepo, paul)
      refute note == @note

      assert {holds(RestoredRepo, bob), holds(RestoredRepo, eve)} == before
      # the tombstone of the original erasure stands
      {:ok, again} = FileBacked.attest(alice)
      assert {again.attestation_id, again.destroyed_at} == {original.attestation_id, original.destroyed_at}
      assert Erasure.latest_report(alice, repo: RestoredRepo).attestation_id == original.attestation_id

      assert [event] = audits(RestoredRepo)
      assert event.event == "erasures_reapplied"
      assert event.detail =~ "count=2 subjects=#{Enum.join(set, ",")} not_completed=0 source=database"

      # a second run finds nothing
      assert {0, text} = run(:after_restore, ["--from-database" | consent([])])
      assert text =~ "nothing to do"
      assert length(audits(RestoredRepo)) == 2
      # the other database was only read
      assert audits(LiveRepo) == []
    end

    test "when the key folder was put back from an older copy as well, the keys are destroyed again", ctx do
      register_note(LiveRepo)
      alice = person(id("alice"))
      backup!(ctx)
      dek = Path.join([ctx.dir, "subjects", alice <> ".dek"])
      copy = File.read!(dek)
      erase!(alice)
      restore!(ctx)
      File.rm!(Path.join([ctx.dir, "subjects", alice <> ".tombstone"]))
      File.write!(dek, copy)
      masked = Masked.new(token(RestoredRepo, alice), :emails)
      assert {:ok, _} = Vault.reveal(masked, RestoredRepo, subject_id: alice)

      # the folder knows nothing of the erasure now; the other database does
      assert {1, text} = run(:after_restore, ["--no-other-source", "--reason", "gone"])
      assert text =~ "0 subjects whose erasure"
      System.put_env(@url_var, url(ctx.config, ctx.live))
      assert {0, _} = run(:after_restore, ["--from-database" | consent([alice])])
      refute File.exists?(dek)
      assert {:error, :shredded} = Vault.reveal(masked, RestoredRepo, subject_id: alice)
      assert holds(RestoredRepo, alice).report == "shredded"
    end

    test "another count or another set changes nothing", ctx do
      %{alice: alice, paul: paul} = world(ctx)
      System.put_env(@url_var, url(ctx.config, ctx.live))
      set = Enum.sort([alice, paul])

      for argv <- [["--count", "1", "--set", Reconcile.digest(set)], ["--count", "2", "--set", Reconcile.digest([alice])], ["--count", "2"], ["--set", Reconcile.digest(set)]] do
        assert {1, text} = run(:after_restore, ["--from-database" | argv])
        assert text =~ "nothing was changed"
        # an argument that is missing is said, a wrong one is not a question of usage
        assert text =~ "usage: " == length(argv) < 4
        assert holds(RestoredRepo, alice).report == nil
      end

      assert audits(RestoredRepo) == []
      # control: the right pair acts
      assert {0, _} = run(:after_restore, ["--from-database" | consent(set)])
      assert holds(RestoredRepo, alice).report == "shredded"
    end

    test "a second kms command at the same time changes nothing", ctx do
      %{alice: alice} = world(ctx)
      argv = ["--no-other-source", "--reason", "the old volume is gone" | consent([alice])]
      {:ok, holder} = Postgrex.start_link(RestoredRepo.config() |> Keyword.take([:hostname, :port, :username, :password, :database, :socket_dir, :socket]))
      Postgrex.query!(holder, "BEGIN", [])
      Postgrex.query!(holder, "SELECT pg_try_advisory_xact_lock(hashtext($1))", ["samen_kms_reconcile"])

      assert {1, text} = run(:after_restore, argv)
      assert text =~ "another kms command is running"
      assert holds(RestoredRepo, alice).report == nil

      Postgrex.query!(holder, "ROLLBACK", [])
      GenServer.stop(holder)
      assert {0, _} = run(:after_restore, argv)
    end

    test "while it runs, no other kms command acts", ctx do
      %{alice: alice} = world(ctx)
      test = self()
      seen = fn _plan -> send(test, {:other, Reconcile.reshred!(RestoredRepo, 0, Reconcile.digest([]))}) end
      assert {:ok, %{count: 1}} = AfterRestore.reapply!(RestoredRepo, {:none, "lost"}, 1, Reconcile.digest([alice]), on_plan: seen)
      assert_received {:other, {:error, :another_run_in_progress}}
      # control: the lock is free afterwards
      assert {:ok, %{count: 0}} = Reconcile.reshred!(RestoredRepo, 0, Reconcile.digest([]))
    end

    test "with no other source it needs a reason, finds what the key store knows and says what it cannot find", ctx do
      %{alice: alice, paul: paul} = world(ctx)

      for reason <- [[], ["--reason", "  "]] do
        assert {1, text} = run(:after_restore, ["--no-other-source" | reason] ++ consent([alice]))
        assert text =~ "needs --reason"
      end

      capture_log(fn ->
        assert {1, text} = run(:after_restore, ["--no-other-source", "--reason", "grace@example.com"] ++ consent([alice]))
        assert text =~ "looks like personal data"
      end)

      assert holds(RestoredRepo, alice).report == nil

      # the line it prints carries the reason, quoted for the shell
      assert {1, text} = run(:after_restore, ["--no-other-source", "--reason", "it is gone"])
      assert text =~ "--count 1 --set #{Reconcile.digest([alice])} --no-other-source --reason 'it is gone'"

      assert {0, text} = run(:after_restore, ["--no-other-source", "--reason", "the provider  deleted it"] ++ consent([alice]))
      assert text =~ "the erasure of a person with no vaulted data is not in the key store and is not found"
      assert holds(RestoredRepo, alice).report == "shredded"
      assert holds(RestoredRepo, paul).report == nil
      assert [%{detail: detail}] = audits(RestoredRepo)
      assert detail =~ ~s(source=none reason="the provider deleted it")
    end

    test "an erasure that is refused leaves that person as they were and does not stop the others", ctx do
      %{alice: alice, bob: bob} = world(ctx)
      # bob is erased in the live database as well, and his key file is then missing instead of destroyed
      erase!(bob)
      subjects = Path.join(ctx.dir, "subjects")
      File.rm!(Path.join(subjects, bob <> ".tombstone"))
      System.put_env(@url_var, url(ctx.config, ctx.live))
      {_, text} = run(:after_restore, ["--from-database"])
      [_, line] = Regex.run(~r/to act on exactly this set: mix acme\.kms\.after_restore (.*)/, text)

      assert {1, text} = run(:after_restore, String.split(line))
      assert text =~ "applied the erasure of 2 subject(s) again"
      assert text =~ "not completed for 1 subject(s)"
      assert text =~ "#{bob}: the key is missing for 1 live value(s)"
      assert %{report: nil, note: @note, vault: :live} = holds(RestoredRepo, bob)
      assert holds(RestoredRepo, alice).report == "shredded"
      assert [%{detail: detail}] = audits(RestoredRepo)
      assert detail =~ "not_completed=1"
      refute detail =~ bob

      # it is found again
      assert {1, text} = run(:after_restore, ["--from-database"])
      assert text =~ "1 subjects whose erasure this database does not hold"
    end

    test "a run in which every erasure is refused does not say that there was nothing to do", ctx do
      %{alice: alice} = world(ctx)
      # the tombstone is there, and the erasure is refused because an erasure arm of the app names no table of this database
      arm = [bidx_specs: [%{table_name: "no_such_table", bidx_column: "email_bidx", subject_column: "id"}]]
      argv = ["--no-other-source", "--reason", "gone" | consent([alice])]
      assert {1, text} = run(:after_restore, argv, erasure: arm)
      refute text =~ "nothing to do"
      assert text =~ "#{alice}: {:raised, :undefined_table}"
      assert [%{detail: detail}] = audits(RestoredRepo)
      assert detail =~ "count=0"
      assert detail =~ "not_completed=1"
      assert text =~ "not completed for 1 subject(s)"
      assert %{note: @note, report: nil} = holds(RestoredRepo, alice)
      # any other raise is named with its kind and place, never its message
      broken = [bidx_specs: [%{table_name: "no; such", bidx_column: "email_bidx", subject_column: "id"}]]
      assert {1, text} = run(:after_restore, argv, erasure: broken)
      assert text =~ ~r/\{:raised, ArgumentError, "lib\/samen\/auth\/blind_index_erasure\.ex:\d+"\}/
      refute text =~ "no; such"

      # control: with the app's own arm the same line acts
      assert {0, text} = run(:after_restore, argv)
      refute text =~ "not completed"
    end

    defmodule Files do
      @moduledoc false
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        allow_unregistered?(true)
      end
    end

    defmodule StoredFile do
      @moduledoc false
      use Ash.Resource, domain: Samen.KmsAfterRestoreTest.Files, validate_domain_inclusion?: false, data_layer: Ash.DataLayer.Ets

      attributes do
        uuid_primary_key(:id, writable?: true)
        attribute(:person_id, :string, public?: true)
        attribute(:storage_key, :string, public?: true)
      end

      actions do
        defaults([:read, create: :*])
      end
    end

    test "a stored file that could not be removed is named, and the exit code says so", ctx do
      %{alice: alice, paul: paul} = world(ctx)
      System.put_env(@url_var, url(ctx.config, ctx.live))
      # a record with no storage key cannot be deleted by the file arm
      StoredFile |> Ash.Changeset.for_create(:create, %{person_id: alice}) |> Ash.create!(authorize?: false)
      arm = [file_specs: [%{file_module: StoredFile, subject_field: :person_id}]]

      capture_log(fn -> send(self(), run(:after_restore, ["--from-database" | consent(Enum.sort([alice, paul]))], erasure: arm)) end)
      assert_received {1, text}
      assert text =~ "the stored files of 1 subject(s) could not be removed; see their erasure report and the log, and remove them by hand:\n  #{alice}"
      assert holds(RestoredRepo, alice).report == "shredded"
    end

    test "the stored files the app configures and those its resources declare are both cleared, the app's own entry first", ctx do
      %{alice: alice} = world(ctx)
      alias SamenCore.Support.CrmScopeFixture.Attachment
      test = self()
      # an entry of the app's own: its hold must be asked
      held = %{file_module: StoredFile, subject_field: :person_id, hold?: fn row -> is_tuple(send(test, {:hold_asked, row.person_id})) end}
      [derived] = Erasure.default_specs(resources: [Attachment]).file_erasure_specs
      also_derived = Map.put(derived, :hold?, fn _row -> true end)
      StoredFile |> Ash.Changeset.for_create(:create, %{person_id: alice}) |> Ash.create!(authorize?: false)
      Application.put_env(:samen_core, :file_erasure_specs, [held])

      # control: what the resource declares is added to what the app configures
      assert Enum.map(AfterRestore.file_specs(resources: [Attachment]), & &1.file_module) == [StoredFile, Attachment]
      Application.put_env(:samen_core, :file_erasure_specs, [held, also_derived])
      assert AfterRestore.file_specs(resources: [Attachment]) == [held, also_derived]

      capture_log(fn ->
        argv = ["--no-other-source", "--reason", "gone" | consent([alice])]
        send(test, run(:after_restore, argv, derive: [resources: [Attachment]]))
      end)

      assert_received {0, _text}
      assert_received {:hold_asked, ^alice}
      report = Erasure.latest_report(alice, repo: RestoredRepo).tiers["file_blobs"]
      assert [%{"file_resource" => own, "holds_skipped" => 1} | derived] = report
      assert own == inspect(StoredFile)
      assert Enum.map(derived, & &1["file_resource"]) == [inspect(Attachment)]
      # the configuration of the app is as it was
      assert Application.get_env(:samen_core, :file_erasure_specs) == [held, also_derived]
    end

    test "an erasure this database started and did not finish is applied", ctx do
      %{alice: alice} = world(ctx)
      RestoredRepo.insert!(%Samen.Erasure.Report{subject_id: alice, outcome: "pending", tiers: %{}, recorded_at: DateTime.utc_now()})
      assert {0, _} = run(:after_restore, ["--no-other-source", "--reason", "gone" | consent([alice])])
      assert holds(RestoredRepo, alice).report == "shredded"
    end

    test "an app whose stored files are all removed is told nothing about them", ctx do
      %{alice: alice} = world(ctx)
      arm = [file_specs: [%{file_module: StoredFile, subject_field: :person_id}]]
      assert {0, text} = run(:after_restore, ["--no-other-source", "--reason", "gone" | consent([alice])], erasure: arm)
      refute text =~ "stored files"
    end

    test "names an erasure that was started and not finished on the other database, and does not apply it", ctx do
      %{alice: alice, paul: paul, bob: bob} = world(ctx)
      now = DateTime.utc_now()
      LiveRepo.insert!(%Samen.Erasure.Report{subject_id: bob, outcome: "pending", tiers: %{}, recorded_at: now})
      System.put_env(@url_var, url(ctx.config, ctx.live))
      assert {0, text} = run(:after_restore, ["--from-database" | consent(Enum.sort([alice, paul]))])
      assert text =~ "started and not finished there, and not in this set; ask for them again: 1\n  #{bob}"
      assert holds(RestoredRepo, bob).report == nil
    end

    test "a run acts on at most the bound and the next one takes the rest", ctx do
      %{alice: alice, paul: paul} = world(ctx)
      [first, second] = Enum.sort([alice, paul])
      System.put_env(@url_var, url(ctx.config, ctx.live))
      assert {0, text} = run(:after_restore, ["--from-database" | consent([first])], max: 1, page_size: 1)
      assert text =~ "more subjects exist: run the command again"
      assert holds(RestoredRepo, second).report == nil
      assert {0, text} = run(:after_restore, ["--from-database" | consent([second])], max: 1, page_size: 1)
      refute text =~ "more subjects exist"
      assert holds(RestoredRepo, second).report
    end

    test "a later erasure of a person this database already holds one of is applied; an earlier one is not", ctx do
      %{eve: eve} = world(ctx)
      LiveRepo.query!("UPDATE pat_patient SET pat_care_note = 'new note' WHERE pat_subject_id = $1", [eve])
      RestoredRepo.query!("UPDATE pat_patient SET pat_care_note = 'new note' WHERE pat_subject_id = $1", [eve])
      System.put_env(@url_var, url(ctx.config, ctx.live))
      {_, text} = run(:after_restore, ["--from-database"])
      refute text =~ eve

      erase!(eve)
      {_, text} = run(:after_restore, ["--from-database"])
      assert text =~ eve
    end
  end

  describe "the other source must be this app's earlier database" do
    test "each source that cannot be it is refused by name, with no address and nothing changed", ctx do
      %{alice: alice} = world(ctx)
      yes = consent([alice])

      for unset <- [fn -> System.delete_env(@url_var) end, fn -> System.put_env(@url_var, "") end] do
        unset.()
        assert {1, text} = run(:after_restore, ["--from-database" | yes])
        assert text =~ "SAMEN_ERASURES_DATABASE_URL is not set"
      end

      for {value, says} <- [
            {"not a url", "is not a database address"},
            {"postgres://a:b@localhost", "is not a database address"},
            {url(ctx.config, ctx.live <> "_9"), "could not be read"},
            {url(ctx.config, ctx.restored), "names this very database"}
          ] do
        System.put_env(@url_var, value)
        capture_log(fn -> send(self(), run(:after_restore, ["--from-database" | yes])) end)
        assert_received {1, text}
        assert text =~ says
        assert text =~ "nothing was changed"
        refute text =~ value
      end

      # bound to another key store
      LiveRepo.query!("UPDATE kms_store_binding SET store_id = $1", [String.duplicate("a", 64)])
      System.put_env(@url_var, url(ctx.config, ctx.live))
      assert {1, text} = run(:after_restore, ["--from-database" | yes])
      assert text =~ "bound to another key store"

      LiveRepo.query!("DROP TABLE era_erasure_report")
      assert {1, text} = run(:after_restore, ["--from-database" | yes])
      assert text =~ "holds no erasure reports"

      assert holds(RestoredRepo, alice).report == nil
      # the app's own repo is in use again after every one of them
      assert RestoredRepo.get_dynamic_repo() == RestoredRepo
      # control: the same consent acts on a usable source
      assert {0, _} = run(:after_restore, ["--no-other-source", "--reason", "gone" | yes])
    end

    test "a database that does not name its key store is read, and the command says that it could not compare", ctx do
      %{alice: alice, paul: paul} = world(ctx)
      LiveRepo.query!("DELETE FROM kms_store_binding")
      System.put_env(@url_var, url(ctx.config, ctx.live))
      assert {0, text} = run(:after_restore, ["--from-database" | consent(Enum.sort([alice, paul]))])
      assert text =~ "do not both name their key store"
    end

    test "a key directory of another database refuses the command", ctx do
      %{alice: alice} = world(ctx)
      other = Path.join(@base_dir, "other#{System.unique_integer([:positive])}")
      File.mkdir_p!(other)
      on_exit(fn -> File.rm_rf!(other) end)
      Application.put_env(:samen_core, :kms_key_dir, other)
      :ok = FileBacked.init!()
      assert {1, text} = run(:after_restore, ["--no-other-source", "--reason", "gone" | consent([alice])])
      assert text =~ "refused: the key store is not usable"
      assert holds(RestoredRepo, alice).report == nil
    end

    test "the refusal without a reason prints a line that asks for one", ctx do
      world(ctx)
      assert {1, text} = run(:after_restore, ["--no-other-source"])
      assert text =~ "usage: kms.after_restore --no-other-source --reason TEXT --count N --set DIGEST"
      assert text =~ "--no-other-source needs --reason with a text"
    end

    test "exactly one source is named" do
      for argv <- [[], ["--from-database", "--no-other-source", "--reason", "x"], ["--from-database", "--reason", "x"], ["--from-list", "a", "--from-database"], ["--from-list", ""], ["--from-database", "extra"], ["--bogus"]] do
        assert {1, text} = run(:after_restore, argv, repo: LiveRepo)
        assert text =~ "usage: kms.after_restore --from-database | --from-list FILE | --no-other-source --reason TEXT"
      end
    end
  end

  describe "the erasure list" do
    test "written on the database in use, it is a source for the restored one", ctx do
      %{alice: alice, paul: paul} = world(ctx)
      path = Path.join(ctx.dir, "erasures.tsv")
      assert {0, text} = run(:erasure_list, ["--out", path], repo: LiveRepo)
      assert text =~ "wrote 3 erasure(s)"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      refute File.read!(path) =~ @note

      set = Enum.sort([alice, paul])
      {1, text} = run(:after_restore, ["--from-list", path])
      assert text =~ "the erasure list: 2 erasure(s) this database does not hold"
      assert {0, _} = run(:after_restore, ["--from-list", path | consent(set)])
      assert holds(RestoredRepo, paul).report == "absent"
      assert [%{detail: detail}] = audits(RestoredRepo)
      assert detail =~ "source=list"

      # an existing file is never overwritten
      whole = File.read!(path)
      assert {1, text} = run(:erasure_list, ["--out", path], repo: LiveRepo)
      assert text =~ "could not be written"
      assert File.read!(path) == whole

      for argv <- [[], ["--out", ""], ["--out", path, "extra"]] do
        assert {1, text} = run(:erasure_list, argv, repo: LiveRepo)
        assert text =~ "usage: kms.erasure_list --out FILE"
      end
    end

    test "a list that is not whole is refused", ctx do
      %{alice: alice} = world(ctx)
      path = Path.join(ctx.dir, "erasures.tsv")
      {:ok, 3} = ErasureList.write(LiveRepo, path)
      whole = File.read!(path)
      [header, one | rest] = String.split(whole, "\n")

      broken = %{
        "cut after an entry" => {Enum.join([header, one], "\n") <> "\n", "no closing line"},
        "cut in the closing line" => {String.trim_trailing(whole, "\n"), "no closing line"},
        "an entry taken out" => {Enum.join([header | rest], "\n"), "number or the digest"},
        "a subject changed" => {String.replace(whole, alice, "someone-else"), "number or the digest"},
        "another file" => {"hello\n", "first line"},
        "empty" => {"", "first line"},
        "an outcome nobody writes" => {String.replace(whole, "\tabsent\t", "\tgone\t"), "a line is not an entry"},
        "a time that is none" => {String.replace(whole, ~r/\d{4}-\d\d-\d\dT/, "", global: false), "a line is not an entry"}
      }

      for {name, {text, says}} <- broken do
        File.write!(path, text)
        assert {1, out} = run(:after_restore, ["--from-list", path | consent([alice])])
        assert out =~ "the erasure list is not usable: ", name
        assert out =~ says, name
      end

      File.rm!(path)
      assert {1, out} = run(:after_restore, ["--from-list", path | consent([alice])])
      assert out =~ "the erasure list cannot be read"
      assert holds(RestoredRepo, alice).report == nil

      # control: the whole file reads back what was written
      File.write!(path, whole)
      {:ok, database} = ErasureList.read_database(LiveRepo)
      assert ErasureList.read_file(path) == {:ok, database}
      assert database.store_id
      assert %{attestation_id: <<_, _::binary>>} = Enum.find(database.entries, &(&1.subject_id == alice))
    end

    test "a list of a database that names no key store reads back as one", ctx do
      world(ctx)
      LiveRepo.query!("DELETE FROM kms_store_binding")
      path = Path.join(ctx.dir, "erasures.tsv")
      {:ok, 3} = ErasureList.write(LiveRepo, path)
      assert {:ok, %{store_id: nil, entries: [_, _, _] = entries}} = ErasureList.read_file(path)
      # a person with no vaulted data has no attestation
      assert Enum.any?(entries, &(&1.attestation_id == nil))
      {1, text} = run(:after_restore, ["--from-list", path])
      assert text =~ "the erasure list and this database do not both name their key store"

      LiveRepo.query!("DROP TABLE kms_store_binding")
      assert {:ok, %{store_id: nil}} = ErasureList.read_database(LiveRepo)
      LiveRepo.query!("DROP TABLE era_erasure_report")
      assert {1, text} = run(:erasure_list, ["--out", path <> "2"], repo: LiveRepo)
      assert text =~ "this database holds no erasure reports"
      refute File.exists?(path <> "2")
    end

    test "a later unfinished attempt does not hide the completed erasure before it", ctx do
      %{alice: alice} = world(ctx)
      LiveRepo.insert!(%Samen.Erasure.Report{subject_id: alice, outcome: "pending", tiers: %{}, recorded_at: DateTime.utc_now()})
      {:ok, %{entries: entries}} = ErasureList.read_database(LiveRepo)
      assert for(e <- entries, e.subject_id == alice, do: e.outcome) == ["shredded", "pending"]
    end
  end

  describe "what else says so" do
    test "the place an erasure raised at is the nearest framework frame that has a file", _ctx do
      stack = [
        {Enum, :map, 2, [file: ~c"lib/enum.ex", line: 1]},
        {Samen.Vault, :no_file, 1, []},
        {Samen.Erasure, :shred, 2, [file: ~c"lib/samen/erasure.ex", line: 7]}
      ]

      assert AfterRestore.place(stack) == "lib/samen/erasure.ex:7"
      assert AfterRestore.place(Enum.take(stack, 2)) == "unknown"
    end

    test "kms.report counts the subjects erased in the key store that this database holds no erasure of", ctx do
      %{alice: alice} = world(ctx)
      assert {0, text} = run(:report, [])
      assert text =~ "subjects erased in the key store with no completed erasure in this database: 1"
      assert text =~ "mix acme.kms.after_restore"
      assert {0, _} = run(:after_restore, ["--no-other-source", "--reason", "gone" | consent([alice])])
      assert {0, text} = run(:report, [])
      assert text =~ "with no completed erasure in this database: 0"
      refute text =~ "kms.after_restore"
    end

    test "a key store whose erased subjects cannot be read is reported, and the command refuses", ctx do
      %{alice: alice} = world(ctx)
      subjects = Path.join(ctx.dir, "subjects")
      File.rename!(subjects, subjects <> ".aside")
      File.write!(subjects, "")

      log =
        capture_log(fn ->
          assert AfterRestore.unrecorded_count(RestoredRepo) == :unknown
          assert {1, text} = run(:after_restore, ["--no-other-source", "--reason", "gone" | consent([alice])])
          assert text =~ "refused: the key store is not usable"
        end)

      assert log =~ "read failed read=kms_erased_subjects"
      File.rm!(subjects)
      File.rename!(subjects <> ".aside", subjects)
      # control: the store answers, and nothing is reported
      assert capture_log(fn -> assert AfterRestore.unrecorded_count(RestoredRepo) == 1 end) == ""
      assert holds(RestoredRepo, alice).report == nil
    end

    defmodule CannotList do
      @moduledoc false
      # the file store without `list_shredded_subjects/0`
      for {name, arity} <- FileBacked.__info__(:functions), name != :list_shredded_subjects, args = Macro.generate_arguments(arity, __MODULE__) do
        defdelegate unquote(name)(unquote_splicing(args)), to: FileBacked
      end
    end

    test "a key store that cannot list its erased subjects says so, and only another source is a source", ctx do
      %{alice: alice, paul: paul} = world(ctx)
      Application.put_env(:samen_core, :kms_adapter, CannotList)
      assert {0, text} = run(:report, [])
      assert text =~ "with no completed erasure in this database: unknown"
      assert {1, text} = run(:after_restore, ["--no-other-source", "--reason", "gone" | consent([alice])])
      assert text =~ "this key store cannot list the subjects it has erased"
      System.put_env(@url_var, url(ctx.config, ctx.live))
      assert {0, text} = run(:after_restore, ["--from-database" | consent(Enum.sort([alice, paul]))])
      assert text =~ "key store: cannot list"
      assert holds(RestoredRepo, alice).report == "shredded"
    end

    test "the line to run is printed for the shell, in the release form and the mix form", _ctx do
      extra = ["--no-other-source", "--reason", "it's gone"]
      release = [app: "acme", form: :release, release: "Acme.Release"]

      assert Reconcile.command_line(:after_restore, 1, "abc", release, extra) ==
               ~S|bin/acme eval 'Acme.Release.kms_after_restore(["--count", "1", "--set", "abc", "--no-other-source", "--reason", "it'\''s gone"])'|

      assert Reconcile.command_line(:after_restore, 1, "abc", [app: "acme"], extra) ==
               ~S|mix acme.kms.after_restore --count 1 --set abc --no-other-source --reason 'it'\''s gone'|
    end

    test "AI summaries that cannot be found by subject are named when the database has any", ctx do
      %{alice: alice} = world(ctx)
      argv = ["--no-other-source", "--reason", "gone" | consent([alice])]
      RestoredRepo.query!("DROP TABLE IF EXISTS ai_agent_fold_source CASCADE")
      RestoredRepo.query!("CREATE TABLE ai_agent_fold_source (x int)")
      RestoredRepo.query!("INSERT INTO ai_agent_fold_source VALUES (1)")
      assert {0, text} = run(:after_restore, argv)
      assert text =~ "AI summaries that cite these subjects cannot be found by subject any more"
      # control: without a summary the command does not mention any
      RestoredRepo.query!("DELETE FROM ai_agent_fold_source")
      RestoredRepo.delete_all(from(r in Samen.Erasure.Report, where: r.subject_id == ^alice))
      assert {0, text} = run(:after_restore, argv)
      refute text =~ "AI summaries"
      assert Erasure.latest_report(alice, repo: RestoredRepo).tiers["derived_summaries"]["invalidation"] == "unavailable"
    end
  end

  describe "the key stores list the subjects they erased" do
    test "both adapters list the tombstones, and only those; an unreadable store lists nothing", ctx do
      for adapter <- [FileBacked, Samen.Kms.InMemory] do
        {gone, kept} = {id("gone"), id("kept")}
        {:ok, _} = adapter.generate_subject_key(gone)
        {:ok, _} = adapter.generate_subject_key(kept)
        {:ok, _} = adapter.shred(gone)
        assert {:ok, ids} = adapter.list_shredded_subjects()
        assert gone in ids
        refute kept in ids
      end

      File.rm_rf!(Path.join(ctx.dir, "subjects"))
      File.write!(Path.join(ctx.dir, "subjects"), "")
      capture_log(fn -> assert {:error, _} = FileBacked.list_shredded_subjects() end)
    end
  end
end
