defmodule Samen.VaultKeyMissingTest do
  @moduledoc """
  A missing key is never silently replaced. `Samen.Vault.ensure_subject_key/2` consults the vault (`vault_state/2`)
  before it lets the key store create a key:

    * the store holds an active key: ok
    * the store holds a tombstone: `{:error, :shredded}`
    * no key, and the vault holds no live row (none, or only `key_lost` rows): the key is created
    * no key, and the vault holds live rows: the store is asked once more; still none is `{:error, :key_missing}`
    * no key, and the vault holds only shredded rows: `{:error, :shredded}`
    * the store answers with an error: that error, and no key is created

  Every refusal pairs with a positive control (a new subject gets a key; a `key_lost`-only subject gets a key).
  The tests are about the file-backed store, so each one has its own key directory and creates only a few keys.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Erasure
  alias Samen.Kms.FileBacked
  alias Samen.Vault
  alias Samen.Vault.VaultRow

  @repo SamenCore.TestRepo
  @base Path.join(Mix.Project.build_path(), "vault_key_missing_test")

  defmodule ScriptedKms do
    @moduledoc false
    # The file-backed store, except that `attest/1` answers from a script kept in the test process (the answers
    # are consumed in order, then the real store answers), and every `generate_subject_key/1` is reported.
    @behaviour Samen.Kms
    alias Samen.Kms.FileBacked, as: F

    @impl true
    def attest(subject) do
      case Process.get(:attest_script, []) do
        [answer | rest] ->
          Process.put(:attest_script, rest)
          answer

        [] ->
          F.attest(subject)
      end
    end

    @impl true
    def generate_subject_key(subject) do
      send(self(), {:generate_subject_key, subject})

      case Process.get(:generate_answer) do
        nil -> F.generate_subject_key(subject)
        answer -> answer
      end
    end

    @impl true
    defdelegate unwrap(s), to: F
    @impl true
    defdelegate shred(s), to: F
    @impl true
    defdelegate backups_disabled?(), to: F
    @impl true
    defdelegate key_material_present?(s), to: F
    @impl true
    defdelegate pseudonym(a, b), to: F
  end

  setup do
    Samen.TestSandbox.shared!(@repo)
    FileBacked.simulate_outage(false)

    dir = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    saved_dir = Application.get_env(:samen_core, :kms_key_dir)
    Application.put_env(:samen_core, :kms_key_dir, dir)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    :ok = FileBacked.init!()

    on_exit(fn ->
      if saved_dir,
        do: Application.put_env(:samen_core, :kms_key_dir, saved_dir),
        else: Application.delete_env(:samen_core, :kms_key_dir)

      Application.put_env(:samen_core, :kms_adapter, FileBacked)
      FileBacked.simulate_outage(false)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp subj, do: "vkm-#{System.unique_integer([:positive])}"
  defp dek(dir, s), do: Path.join([dir, "subjects", s <> ".dek"])
  defp tomb(dir, s), do: Path.join([dir, "subjects", s <> ".tombstone"])

  defp vault_rows(s) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        @repo,
        "SELECT token, state, ciphertext FROM pii_vault WHERE subject_id = $1 ORDER BY token",
        [s]
      )

    rows
  end

  defp insert_row(s, state) do
    %VaultRow{}
    |> Ecto.Changeset.change(
      token: "vt_vkm_#{System.unique_integer([:positive])}",
      subject_id: s,
      vault_name: "pii_email",
      field_name: "emails",
      ciphertext: :crypto.strong_rand_bytes(40),
      label: "pii_email/emails",
      state: state
    )
    |> @repo.insert!()
  end

  describe "vault_state/2" do
    test "reports the state of the subject's rows, strongest first" do
      s = subj()
      assert Vault.vault_state(s, @repo) == :none

      insert_row(s, "key_lost")
      assert Vault.vault_state(s, @repo) == :lost

      insert_row(s, "shredded")
      assert Vault.vault_state(s, @repo) == :erased

      insert_row(s, "active")
      assert Vault.vault_state(s, @repo) == :live
    end

    test "is about this subject's rows only" do
      mine = subj()
      other = subj()
      insert_row(other, "active")

      assert Vault.vault_state(mine, @repo) == :none
      assert Vault.vault_state(other, @repo) == :live
    end

    test "is one query, and that exact statement is served by an index on subject_id" do
      s = subj()
      insert_row(s, "active")

      statements = capture_queries(fn -> assert Vault.vault_state(s, @repo) == :live end)
      assert [{query, params}] = statements
      assert query =~ "pii_vault"
      assert query =~ "GROUP BY"

      # EXPLAIN of the very statement (text and parameters) the call sent. With sequential scans off the planner
      # shows the access path that exists for it: this proves an index is usable by that exact statement. Which of
      # the table's subject_id-led indexes the planner picks (`subject_id`, `subject_id, vault_name` or
      # `subject_id, state`) depends on the table's statistics, so the assertion names the condition, not the index.
      # The access path depends on them too: an empty table plans an (Only) Index Scan, a table whose statistics say it
      # holds thousands of rows (committed rows from other modules, an autoanalyze that ran meanwhile) plans a Bitmap Index
      # Scan under a Bitmap Heap Scan. Both are an index serving this statement; a Seq Scan is the failure.
      @repo.transaction(fn ->
        @repo.query!("SET LOCAL enable_seqscan = off")
        %{rows: rows} = @repo.query!("EXPLAIN " <> query, params)

        plan = rows |> List.flatten() |> Enum.join("\n")

        assert plan =~
                 ~r/(Index (Only )?Scan using|Bitmap Index Scan on) pii_vault_subject_id\w*_index/

        assert plan =~ ~r/Index Cond: .*subject_id/
        refute plan =~ "Seq Scan"
      end)
    end

    test "active rows win over erased rows in the same subject" do
      s = subj()
      insert_row(s, "shredded")
      insert_row(s, "active")
      assert Vault.vault_state(s, @repo) == :live
    end
  end

  describe "a key that is missing while the subject has live rows" do
    test "the write is refused with :key_missing, no key is created, the earlier rows are untouched",
         %{dir: dir} do
      # A canonical id: if the report named its subject (as the org of the line) it would show here.
      s = Ash.UUID.generate()
      assert {:ok, token} = Vault.store_field(s, :pii_email, :emails, "first@example.test", @repo)
      assert File.exists?(dek(dir, s))
      before = vault_rows(s)
      assert [[^token, "active", _]] = before

      File.rm!(dek(dir, s))

      log =
        capture_log(fn ->
          assert {:error, :key_missing} =
                   Vault.store_field(s, :pii_email, :emails, "second@example.test", @repo)
        end)

      refute File.exists?(dek(dir, s))
      refute File.exists?(tomb(dir, s))
      assert vault_rows(s) == before

      # The refusal is reported by name and cause, with no value; this call gives no `:locate`, so no record either.
      assert log =~ "write=vault_subject_key"
      assert log =~ "cause=key_missing"
      refute log =~ s
      refute log =~ "example.test"
    end

    test "store_fields and ensure_subject_key refuse the same way", %{dir: dir} do
      s = subj()
      assert {:ok, _} = Vault.store_fields(s, :pii_email, [{:emails, "a@example.test"}], @repo)
      File.rm!(dek(dir, s))

      capture_log(fn ->
        assert {:error, :key_missing} =
                 Vault.store_fields(s, :pii_email, [{:emails, "b@example.test"}], @repo)

        assert {:error, :key_missing} = Vault.ensure_subject_key(s, @repo)
      end)

      refute File.exists?(dek(dir, s))
      assert [[_, "active", _]] = vault_rows(s)
    end

    test "a second look at the store is made once: a key that appeared meanwhile is used" do
      s = subj()
      insert_row(s, "active")
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)

      Process.put(:attest_script, [
        {:ok, %{state: :absent}},
        {:ok, %{state: :active}}
      ])

      assert :ok = Vault.ensure_subject_key(s, @repo)
      refute_received {:generate_subject_key, _}
    end

    test "a second look that finds a tombstone is :shredded, and one that errs hands the error through" do
      s = subj()
      insert_row(s, "active")
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)

      Process.put(:attest_script, [{:ok, %{state: :absent}}, {:ok, %{state: :shredded}}])
      assert {:error, :shredded} = Vault.ensure_subject_key(s, @repo)

      Process.put(:attest_script, [{:ok, %{state: :absent}}, {:error, :unavailable}])
      assert {:error, :unavailable} = Vault.ensure_subject_key(s, @repo)

      refute_received {:generate_subject_key, _}
    end

    test "a subject with both live and erased rows and no key is :key_missing, never :shredded and never a new key",
         %{dir: dir} do
      s = subj()
      insert_row(s, "shredded")
      insert_row(s, "active")

      capture_log(fn -> assert {:error, :key_missing} = Vault.ensure_subject_key(s, @repo) end)
      refute File.exists?(dek(dir, s))
    end

    test "control: with the key present the same write succeeds", %{dir: dir} do
      s = subj()
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "a@example.test", @repo)
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "b@example.test", @repo)
      assert File.exists?(dek(dir, s))
      assert length(vault_rows(s)) == 2
    end
  end

  describe "a subject with a tombstone or with erased rows never gets a key" do
    test "end to end through the key store's own refusal: after an erasure the write is :shredded, no key material appears, the subject stays erased",
         %{dir: dir} do
      s = subj()
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "gone@example.test", @repo)
      assert {:ok, _} = Erasure.shred(s)
      assert Erasure.erased?(s)
      refute File.exists?(dek(dir, s))

      assert {:error, :shredded} =
               Vault.store_field(s, :pii_email, :emails, "again@example.test", @repo)

      assert {:error, :shredded} =
               Vault.store_fields(s, :pii_email, [{:emails, "again@example.test"}], @repo)

      assert {:error, :shredded} = Vault.ensure_subject_key(s, @repo)

      refute File.exists?(dek(dir, s))
      assert Erasure.erased?(s)
      assert {:ok, %{state: :shredded}} = FileBacked.attest(s)
    end

    test "a subject whose rows are all erased is :shredded even where the store holds no tombstone",
         %{dir: dir} do
      s = subj()
      insert_row(s, "shredded")

      assert {:error, :shredded} = Vault.ensure_subject_key(s, @repo)
      refute File.exists?(dek(dir, s))
      assert {:ok, %{state: :absent}} = FileBacked.attest(s)
    end

    test "end to end through the key store's own refusal: a tombstone in the store is :shredded whatever the vault holds",
         %{dir: dir} do
      s = subj()
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "x@example.test", @repo)
      assert {:ok, _} = Vault.shred(s)
      assert File.exists?(tomb(dir, s))

      assert {:error, :shredded} = Vault.ensure_subject_key(s, @repo)
      refute File.exists?(dek(dir, s))
    end
  end

  describe "a store that attests a tombstone" do
    test "the tombstone is refused before any key is asked for" do
      s = subj()
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)
      Process.put(:attest_script, [{:ok, %{state: :shredded}}])
      Process.put(:generate_answer, {:ok, "a key the store would hand out"})

      assert {:error, :shredded} = Vault.ensure_subject_key(s, @repo)
      refute_received {:generate_subject_key, _}
    end
  end

  describe "a store that cannot answer" do
    test "the error is handed through and no key is created" do
      s = subj()
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)
      Process.put(:attest_script, [{:error, :unavailable}])

      assert {:error, :unavailable} = Vault.ensure_subject_key(s, @repo)
      refute_received {:generate_subject_key, _}

      # Any other error is handed through the same way.
      Process.put(:attest_script, [{:error, :something_else}])
      assert {:error, :something_else} = Vault.ensure_subject_key(s, @repo)
      refute_received {:generate_subject_key, _}
    end

    test "a key that cannot be written is the store's :unavailable, and no row is stored", %{
      dir: dir
    } do
      s = subj()
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)
      Process.put(:generate_answer, {:error, :unavailable})

      assert {:error, :unavailable} =
               Vault.store_field(s, :pii_email, :emails, "w@example.test", @repo)

      assert_received {:generate_subject_key, ^s}
      assert vault_rows(s) == []
      refute File.exists?(dek(dir, s))
    end

    test "control: the same subject gets a key once the store answers", %{dir: dir} do
      s = subj()
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)
      Process.put(:attest_script, [{:error, :unavailable}])
      assert {:error, :unavailable} = Vault.ensure_subject_key(s, @repo)

      assert :ok = Vault.ensure_subject_key(s, @repo)
      assert File.exists?(dek(dir, s))
    end
  end

  defmodule RaisingRepo do
    @moduledoc false
    # A repo whose reads fail the way a missing table or an unreachable database does.
    def all(_query), do: raise(Process.get(:repo_error))
  end

  describe "a vault that cannot be read" do
    setup do
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)
      :ok
    end

    for {name, error} <- [
          {"a missing table",
           %Postgrex.Error{
             postgres: %{
               code: :undefined_table,
               pg_code: "42P01",
               message: "relation does not exist",
               severity: "ERROR"
             }
           }},
          {"an unreachable database",
           %DBConnection.ConnectionError{
             message: "connection refused",
             severity: :error,
             reason: :error
           }}
        ] do
      test "#{name} refuses the write with :unavailable, reports it, and creates no key" do
        Process.put(:repo_error, unquote(Macro.escape(error)))
        s = subj()

        log =
          capture_log(fn ->
            assert {:error, :unavailable} = Vault.ensure_subject_key(s, RaisingRepo)
          end)

        refute_received {:generate_subject_key, _}
        assert log =~ "write=vault_subject_key"
        assert log =~ "cause=unavailable"
        refute log =~ s
      end
    end

    test "control: a readable vault creates the key for a new subject" do
      s = subj()
      assert :ok = Vault.ensure_subject_key(s, @repo)
      assert_received {:generate_subject_key, ^s}
    end
  end

  describe "a key store directory that cannot be read (end to end; skipped as root)" do
    @describetag skip:
                   if(match?({"0\n", _}, System.cmd("id", ["-u"])),
                     do: "runs as root: mode 000 does not stop root"
                   )

    test "the write is refused with :unavailable, nothing is created, and the refusal is reported",
         %{dir: dir} do
      s = subj()
      subjects = Path.join(dir, "subjects")
      File.chmod!(subjects, 0o000)
      on_exit(fn -> File.chmod(subjects, 0o700) end)

      log =
        capture_log(fn ->
          assert {:error, :unavailable} =
                   Vault.store_field(s, :pii_email, :emails, "w@example.test", @repo)
        end)

      File.chmod!(subjects, 0o700)
      refute File.exists?(dek(dir, s))
      assert vault_rows(s) == []
      assert log =~ "write=vault_subject_key"
      assert log =~ "cause=unavailable"
      refute log =~ "w@example.test"

      # control: the same write succeeds once the directory is readable
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "w@example.test", @repo)
      assert File.exists?(dek(dir, s))
    end

    test "key_material_present? never reads an unreadable store as destroyed", %{dir: dir} do
      s = subj()
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "p@example.test", @repo)
      subjects = Path.join(dir, "subjects")
      File.chmod!(subjects, 0o000)
      on_exit(fn -> File.chmod(subjects, 0o700) end)

      assert FileBacked.key_material_present?(s) == true
      assert {:error, :unavailable} = capture_log_value(fn -> FileBacked.attest(s) end)
    end
  end

  describe "the key store cannot be looked at (the lstat seam)" do
    test "the vault write is refused with :unavailable and no key is created" do
      s = subj()

      defmodule SeamKms do
        @moduledoc false
        @behaviour Samen.Kms
        alias Samen.Kms.FileBacked, as: F

        defp opts,
          do: [
            lstat: fn path ->
              if String.ends_with?(path, ".dek"), do: {:error, :eacces}, else: File.lstat(path)
            end
          ]

        @impl true
        def attest(s), do: F.attest(s, opts())
        @impl true
        def generate_subject_key(s),
          do:
            (
              send(self(), {:generate_subject_key, s})
              F.generate_subject_key(s)
            )

        @impl true
        def unwrap(s), do: F.unwrap(s, opts())
        @impl true
        def shred(s), do: F.shred(s, opts())
        @impl true
        def backups_disabled?, do: true
        @impl true
        def key_material_present?(s), do: F.key_material_present?(s, opts())
        @impl true
        def pseudonym(a, b), do: F.pseudonym(a, b)
      end

      Application.put_env(:samen_core, :kms_adapter, SeamKms)

      log =
        capture_log(fn ->
          assert {:error, :unavailable} =
                   Vault.store_field(s, :pii_email, :emails, "w@example.test", @repo)
        end)

      refute_received {:generate_subject_key, _}
      assert vault_rows(s) == []
      assert log =~ "write=vault_subject_key"
      assert log =~ "cause=unavailable"
      refute log =~ "w@example.test"
    end
  end

  describe "the refusal names the record" do
    alias SamenCore.Support.Clinical.Patient

    test "a write through an Ash action reports the resource and the canonical record id, never a value",
         %{dir: dir} do
      patient =
        Patient
        |> Ash.Changeset.for_create(:create, %{
          org_id: Ash.UUID.generate(),
          full_name: %{first: "Grace", last: "Hopper"},
          mrn: "MRN-SECRET-42",
          dob: ~D[1906-12-09]
        })
        |> Ash.create!()

      File.rm!(dek(dir, patient.id))

      log =
        capture_log(fn ->
          assert {:error, _} =
                   patient
                   |> Ash.Changeset.for_update(:update, %{mrn: "MRN-NEW-77"})
                   |> Ash.update()
        end)

      assert log =~ "write=vault_subject_key"
      assert log =~ "cause=key_missing"
      assert log =~ "resource=SamenCore.Support.Clinical.Patient"
      assert log =~ "record=#{patient.id}"
      # The reference appears once, as the record: it is not also the report's org.
      assert length(String.split(log, patient.id)) == 2
      refute log =~ "MRN-NEW-77"
      refute log =~ "MRN-SECRET-42"
      refute File.exists?(dek(dir, patient.id))
    end

    test "a direct call can pass the same reference" do
      s = Ash.UUID.generate()
      insert_row(s, "active")

      log =
        capture_log(fn ->
          assert {:error, :key_missing} =
                   Vault.store_field(s, :pii_email, :emails, "v@example.test", @repo,
                     locate: [resource: __MODULE__, record: s]
                   )
        end)

      assert log =~ "record=#{s}"
      assert log =~ "resource=Samen.VaultKeyMissingTest"
      refute log =~ "v@example.test"
    end

    test "a record id that is not a canonical reference is not printed" do
      s = "not a uuid\ncause=forged"
      insert_row(s, "active")

      log =
        capture_log(fn ->
          assert {:error, _} =
                   Vault.store_field(s, :pii_email, :emails, "v@example.test", @repo,
                     locate: [record: s]
                   )
        end)

      refute log =~ "forged"
    end
  end

  describe "controls: a key is still created where nothing is lost" do
    test "a new subject gets a key", %{dir: dir} do
      s = subj()
      refute File.exists?(dek(dir, s))

      assert {:ok, token} = Vault.store_field(s, :pii_email, :emails, "new@example.test", @repo)
      assert File.exists?(dek(dir, s))
      assert {:ok, "new@example.test"} = Vault.reveal(Samen.Masked.new(token, :emails), @repo)
    end

    test "a subject whose only rows are key_lost gets a new key", %{dir: dir} do
      s = subj()
      lost = insert_row(s, "key_lost")
      assert Vault.vault_state(s, @repo) == :lost
      refute File.exists?(dek(dir, s))

      assert {:ok, token} = Vault.store_field(s, :pii_email, :emails, "fresh@example.test", @repo)
      assert File.exists?(dek(dir, s))
      assert {:ok, "fresh@example.test"} = Vault.reveal(Samen.Masked.new(token, :emails), @repo)

      # The lost row is still lost: it was not touched, and it does not open under the new key.
      assert [[_, "active", _], [_, "key_lost", _]] =
               Enum.sort_by(vault_rows(s), fn [_, state, _] -> state end)

      assert Enum.any?(vault_rows(s), fn [t, _, _] -> t == lost.token end)
    end
  end

  defp capture_log_value(fun) do
    parent = self()
    capture_log(fn -> send(parent, {:value, fun.()}) end)

    receive do
      {:value, v} -> v
    end
  end

  # The text and parameters of every SQL statement the repo runs while `fun` runs in this process.
  defp capture_queries(fun) do
    ref = make_ref()
    me = self()
    id = {__MODULE__, ref}

    :telemetry.attach(
      id,
      [:samen_core, :test_repo, :query],
      fn _event, _measure, meta, _config ->
        if self() == me, do: send(me, {ref, {meta.query, meta.params}})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    drain(ref, [])
  end

  defp drain(ref, acc) do
    receive do
      {^ref, query} -> drain(ref, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "FileBacked.store_present?/0" do
    test "is true only with a regular master.key and a subjects/ directory in the configured directory",
         %{dir: dir} do
      assert FileBacked.store_present?()

      File.rm_rf!(Path.join(dir, "subjects"))
      refute FileBacked.store_present?()

      File.mkdir_p!(Path.join(dir, "subjects"))
      assert FileBacked.store_present?()

      File.rm!(Path.join(dir, "master.key"))
      refute FileBacked.store_present?()
    end

    test "is false when no key directory is configured" do
      saved = Application.get_env(:samen_core, :kms_key_dir)
      Application.delete_env(:samen_core, :kms_key_dir)
      System.delete_env("SAMEN_KMS_KEY_DIR")

      try do
        # a production reader with no directory configured has no store to ask
        refute FileBacked.store_present?(fn -> :prod end)
      after
        if saved, do: Application.put_env(:samen_core, :kms_key_dir, saved)
      end
    end
  end

  describe "recorded_lost_count/2 statement timeout" do
    test "a positive timeout is applied and answers; a value outside the accepted range is ignored, not sent to the server" do
      insert_row(subj(), "key_lost")
      n = Vault.recorded_lost_count(@repo)
      assert n >= 1

      assert Vault.recorded_lost_count(@repo, statement_timeout_ms: 400) == n

      # a negative or zero value would be an error or "no limit" at the server: it is read as "none given"
      assert Vault.recorded_lost_count(@repo, statement_timeout_ms: -5) == n
      assert Vault.recorded_lost_count(@repo, statement_timeout_ms: 0) == n
      assert Vault.recorded_lost_count(@repo, statement_timeout_ms: nil) == n
    end
  end
end
