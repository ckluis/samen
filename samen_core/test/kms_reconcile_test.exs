defmodule Samen.KmsReconcileTest do
  @moduledoc """
  An operator can see what the key store and the data disagree about, record that some subjects' keys are lost for
  good, and re-shred the key of an erased subject whose key file came back.

    * `Samen.Kms.Reconcile.report/1` lists the subjects whose vault rows are live while a healthy key store answers
      `:absent` for their key (a tombstone is not lost; an unhealthy store lists nothing);
    * `accept_lost_keys!/2` and `reshred!/2` act only when the number passed equals the number computed when they run;
      any other number changes nothing;
    * accepted rows are `key_lost` (ciphertext and every other column untouched), one audit event per run;
    * an erasure of a subject whose rows are `key_lost` completes with the outcome `key_lost`, never `shredded` or
      `absent`; the key is never re-created, the rows are never decrypted.

  Every test has its own key directory and its own subjects.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure
  alias Samen.Erasure.Report
  alias Samen.Kms.FileBacked
  alias Samen.Kms.Reconcile
  alias Samen.Masked
  alias Samen.Reveal.Grants
  alias Samen.Vault
  alias Samen.Vault.VaultRow
  alias SamenCore.Support.RevealDomain.RevealPerson

  use Samen.MaskingCase

  @repo SamenCore.TestRepo
  @base Path.join(Mix.Project.build_path(), "kms_reconcile_test")
  @audit_subject "kms:reconcile"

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

  defp subj, do: "krc-#{System.unique_integer([:positive])}"
  defp dek(dir, s), do: Path.join([dir, "subjects", s <> ".dek"])
  defp tomb(dir, s), do: Path.join([dir, "subjects", s <> ".tombstone"])

  # a subject with two live rows, whose key then goes missing
  defp lost_subject(dir, s \\ nil) do
    s = s || subj()
    {:ok, _} = Vault.store_field(s, :pii_email, :emails, "a@example.test", @repo)
    {:ok, _} = Vault.store_field(s, :pii_name, :full_name, "Alice Anders", @repo)
    File.rm!(dek(dir, s))
    s
  end

  defp live_subject(s \\ nil) do
    s = s || subj()
    {:ok, _} = Vault.store_field(s, :pii_email, :emails, "b@example.test", @repo)
    s
  end

  defp rows(s) do
    @repo.all(
      from(v in VaultRow,
        where: v.subject_id == ^s,
        order_by: v.token,
        select:
          map(v, [
            :token,
            :subject_id,
            :vault_name,
            :field_name,
            :ciphertext,
            :label,
            :state,
            :erased_at,
            :inserted_at,
            :updated_at
          ])
      )
    )
  end

  defp states(s), do: s |> rows() |> Enum.map(& &1.state) |> Enum.sort()

  defp audits, do: Grants.audit_for(@audit_subject, repo: @repo)

  # the writers with the digest of the set the report lists now (a wrong count is then the only thing that can differ)
  defp accept!(count, opts \\ []),
    do: Reconcile.accept_lost_keys!(@repo, count, Reconcile.report(@repo).lost_digest, opts)

  defp reshred!(count, opts \\ []),
    do: Reconcile.reshred!(@repo, count, Reconcile.report(@repo).reshred_digest, opts)

  defp io do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    push = fn kind -> fn line -> Agent.update(agent, &[{kind, line} | &1]) end end

    {%{stdin: fn -> nil end, out: push.(:out), err: push.(:err)},
     fn -> agent |> Agent.get(& &1) |> Enum.reverse() end}
  end

  describe "report/1" do
    test "lists the subjects whose vault rows are live while the store has no key, and only those",
         %{dir: dir} do
      lost = lost_subject(dir)
      live = live_subject()
      only_plain = subj()
      erased = live_subject()
      assert {:ok, _} = Erasure.shred(erased)
      # sorts after every other subject: the scan's last element is a live subject it skips
      last = "zzz-live-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(last, :pii_email, :emails, "z@example.test", @repo)

      assert %{store: :ok, lost: ids, truncated?: false} = Reconcile.report(@repo)
      assert lost in ids
      refute live in ids
      refute only_plain in ids
      # an erased subject has a tombstone: that key is destroyed, not lost
      refute erased in ids
      assert File.exists?(tomb(dir, erased))

      # a tombstoned key over rows that are still live (a shred that has not been followed by an erasure) is destroyed, not lost
      shredded_live = live_subject()
      assert {:ok, _} = Samen.Kms.shred(shredded_live)
      assert Vault.vault_state(shredded_live, @repo) == :live
      refute shredded_live in Reconcile.report(@repo).lost
    end

    test "an unhealthy store lists nothing as lost and says so; a healthy one lists it", %{
      dir: dir
    } do
      lost = lost_subject(dir)
      assert %{lost: [^lost]} = Reconcile.report(@repo)

      File.write!(Path.join(dir, "master.key"), "short")
      report = Reconcile.report(@repo)
      assert report.store == {:error, :master_wrong_size}
      assert report.lost == []
      refute report.truncated?
    end

    test "a store that says it is unhealthy lists nothing as lost even when its attest answers :absent",
         %{dir: dir} do
      defmodule UnhealthyAbsentKms do
        @moduledoc false
        defdelegate generate_subject_key(s), to: Samen.Kms.FileBacked
        defdelegate unwrap(s), to: Samen.Kms.FileBacked
        defdelegate shred(s), to: Samen.Kms.FileBacked
        defdelegate key_material_present?(s), to: Samen.Kms.FileBacked
        defdelegate pseudonym(a, b), to: Samen.Kms.FileBacked

        def attest(s),
          do:
            {:ok,
             %{
               subject_id: s,
               state: :absent,
               destroyed_at: nil,
               attestation_id: nil,
               km_version: nil,
               checked_at: DateTime.utc_now()
             }}

        def store_status, do: {:error, :directory_replaced}
      end

      lost = lost_subject(dir)
      Application.put_env(:samen_core, :kms_adapter, UnhealthyAbsentKms)

      report = Reconcile.report(@repo)
      assert report.store == {:error, :directory_replaced}
      assert report.lost == []

      # control: the same adapter reporting healthy lists the subject
      defmodule HealthyAbsentKms do
        @moduledoc false
        defdelegate attest(s), to: UnhealthyAbsentKms
        def store_status, do: :ok
      end

      Application.put_env(:samen_core, :kms_adapter, HealthyAbsentKms)
      assert lost in Reconcile.report(@repo).lost
    end

    test "accept records nothing on a store that says it is unhealthy even when its attest answers :absent",
         %{dir: dir} do
      defmodule UnhealthyAbsentKms2 do
        @moduledoc false
        defdelegate generate_subject_key(s), to: Samen.Kms.FileBacked
        defdelegate unwrap(s), to: Samen.Kms.FileBacked
        defdelegate shred(s), to: Samen.Kms.FileBacked
        defdelegate key_material_present?(s), to: Samen.Kms.FileBacked
        defdelegate pseudonym(a, b), to: Samen.Kms.FileBacked

        def attest(s),
          do:
            {:ok,
             %{
               subject_id: s,
               state: :absent,
               destroyed_at: nil,
               attestation_id: nil,
               km_version: nil,
               checked_at: DateTime.utc_now()
             }}

        def store_status, do: {:error, :directory_replaced}
      end

      s = lost_subject(dir)
      before = rows(s)
      Application.put_env(:samen_core, :kms_adapter, UnhealthyAbsentKms2)

      # the count the store's own answers would give: one subject the store claims has no key
      assert {:error, {:store_not_healthy, :directory_replaced}} =
               Reconcile.accept_lost_keys!(@repo, 1, Reconcile.digest([s]))

      assert rows(s) == before
      assert audits() == []
    end

    test "reads the subjects in keyset pages and stops at the bound, saying that more exist", %{
      dir: dir
    } do
      subjects = for _ <- 1..5, do: lost_subject(dir)

      all = Reconcile.report(@repo, page_size: 2, max: 100)
      assert Enum.all?(subjects, &(&1 in all.lost))
      refute all.truncated?
      assert all.lost == Enum.sort(all.lost)
      assert all.lost == Enum.uniq(all.lost)

      # exactly as many as the bound is not "more exist"
      exact = Reconcile.report(@repo, page_size: 2, max: length(all.lost))
      assert exact.lost == all.lost
      refute exact.truncated?

      capped = Reconcile.report(@repo, page_size: 2, max: 3)
      assert length(capped.lost) == 3
      assert capped.truncated?
      assert capped.lost == Enum.take(all.lost, 3)
    end

    test "a subject whose key store answer is an error is counted unknown, never lost", %{
      dir: dir
    } do
      s = lost_subject(dir)
      # a name that is not a regular file where the key file would be: the store cannot tell
      File.mkdir_p!(dek(dir, s))

      report = Reconcile.report(@repo)
      refute s in report.lost
      assert s in report.unknown
    end
  end

  describe "accept_lost_keys!/2" do
    test "a number that is not the computed one changes nothing and returns the computed number and the ids",
         %{dir: dir} do
      a = lost_subject(dir)
      b = lost_subject(dir)
      before = rows(a) ++ rows(b)
      computed = length(Reconcile.report(@repo).lost)

      for wrong <- [computed - 1, computed + 1, 0] do
        assert {:error, {:count_mismatch, ^computed, _digest, ids}} =
                 accept!(wrong)

        assert a in ids and b in ids
      end

      assert rows(a) ++ rows(b) == before
      assert audits() == []

      # positive control: the same call with the computed number acts
      assert {:ok, %{count: ^computed}} = accept!(computed)
      assert states(a) == ["key_lost", "key_lost"]
    end

    test "marks exactly the lost subjects' live rows, touching only the state, and writes one audit event",
         %{dir: dir} do
      a = lost_subject(dir)
      b = lost_subject(dir)
      keep = live_subject()
      kept_rows = rows(keep)
      before = rows(a) ++ rows(b)
      n = length(Reconcile.report(@repo).lost)

      assert {:ok, %{count: ^n, subjects: ids}} = accept!(n)
      assert a in ids and b in ids

      after_rows = rows(a) ++ rows(b)
      assert Enum.map(after_rows, & &1.state) == List.duplicate("key_lost", 4)

      assert Enum.map(after_rows, &Map.delete(&1, :state)) ==
               Enum.map(before, &Map.delete(&1, :state))

      assert rows(keep) == kept_rows

      assert [event] = audits()
      assert event.event == "keys_recorded_lost"
      assert event.actor_id == "server_command"
      assert event.detail =~ "count=#{n}"
      assert event.detail =~ "by=server_command"
      assert event.detail =~ a and event.detail =~ b
      refute event.detail =~ "example.test"
    end

    test "a second run computes 0 and changes nothing, and writes no event", %{dir: dir} do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      assert {:ok, %{count: ^n}} = accept!(n)
      snapshot = rows(s)
      events = length(audits())

      assert {:ok, %{count: 0, subjects: []}} = accept!(0)
      assert {:error, {:count_mismatch, 0, _digest, []}} = accept!(1)
      assert rows(s) == snapshot
      assert length(audits()) == events
    end

    test "refuses on a store that is not healthy, whatever the number, and changes nothing", %{
      dir: dir
    } do
      s = lost_subject(dir)
      before = rows(s)
      File.write!(Path.join(dir, "master.key"), "short")

      assert {:error, {:store_not_healthy, :master_wrong_size}} =
               accept!(1)

      assert {:error, {:store_not_healthy, :master_wrong_size}} =
               accept!(0)

      assert rows(s) == before
      assert audits() == []
    end

    test "refuses while a subject's key cannot be told from absent, and changes nothing", %{
      dir: dir
    } do
      s = lost_subject(dir)
      File.mkdir_p!(dek(dir, s))
      before = rows(s)

      assert {:error, {:store_unreadable, 1}} = accept!(0)
      assert rows(s) == before
    end

    test "a recorded-lost subject whose key file is back is its own class and nothing acts on it",
         %{dir: dir} do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)
      assert {:ok, _} = FileBacked.generate_subject_key(s)

      report = Reconcile.report(@repo)
      assert s in report.recorded_lost_key_present
      refute s in report.lost
      refute s in report.reshred

      snapshot = rows(s)
      assert {:ok, %{count: 0}} = accept!(0)
      assert {:ok, %{count: 0}} = reshred!(0)
      assert rows(s) == snapshot
      assert File.exists?(dek(dir, s))
    end
  end

  describe "reshred!/2" do
    # an erased subject whose key file a restored backup brought back, without its tombstone
    defp resurrect(dir) do
      s = live_subject()
      backup = File.read!(dek(dir, s))
      assert {:ok, %{report: %{outcome: "shredded"}}} = Erasure.shred(s)
      File.write!(dek(dir, s), backup)
      File.rm!(tomb(dir, s))
      s
    end

    test "re-shreds the key of an erased subject whose key came back, only on the computed number",
         %{dir: dir} do
      s = resurrect(dir)
      untouched = live_subject()
      erased_gone = live_subject()
      assert {:ok, _} = Erasure.shred(erased_gone)

      report = Reconcile.report(@repo)
      assert s in report.reshred
      refute untouched in report.reshred
      refute erased_gone in report.reshred
      n = length(report.reshred)

      assert {:error, {:count_mismatch, ^n, _digest, ids}} = reshred!(n + 1)
      assert s in ids
      assert File.exists?(dek(dir, s))
      refute File.exists?(tomb(dir, s))
      assert audits() == []

      assert {:ok, %{count: ^n, subjects: done}} = reshred!(n)
      assert s in done
      refute File.exists?(dek(dir, s))
      assert File.exists?(tomb(dir, s))
      assert {:ok, %{state: :shredded}} = FileBacked.attest(s)
      refute FileBacked.key_material_present?(s)
      assert Erasure.erased?(s, repo: @repo)
      assert File.exists?(dek(dir, untouched))

      assert [event] = audits()
      assert event.event == "keys_reshredded"

      assert event.detail =~ "count=#{n}" and event.detail =~ s and
               event.detail =~ "by=server_command"

      # second run: nothing computed, nothing changes
      assert {:ok, %{count: 0}} = reshred!(0)
      assert length(audits()) == 1
    end

    defmodule FailingShredKms do
      @moduledoc false
      # the file-backed store whose `shred/1` fails for the subjects named in the app env
      defdelegate generate_subject_key(s), to: Samen.Kms.FileBacked
      defdelegate unwrap(s), to: Samen.Kms.FileBacked
      defdelegate attest(s), to: Samen.Kms.FileBacked
      defdelegate key_material_present?(s), to: Samen.Kms.FileBacked
      defdelegate pseudonym(a, b), to: Samen.Kms.FileBacked
      defdelegate backups_disabled?(), to: Samen.Kms.FileBacked
      defdelegate list_active_subjects(), to: Samen.Kms.FileBacked
      defdelegate store_status(), to: Samen.Kms.FileBacked
      defdelegate store_present?(), to: Samen.Kms.FileBacked

      def shred(s) do
        if s in Application.get_env(:samen_core, :failing_shreds, []),
          do: {:error, :boom},
          else: Samen.Kms.FileBacked.shred(s)
      end
    end

    test "a reshred that fails on the k-th key keeps the audit event of the k-1 it destroyed, and the command exits 1 naming the failure",
         %{dir: dir} do
      for _ <- 1..3, do: resurrect(dir)
      report = Reconcile.report(@repo)
      [first, second, third] = report.reshred
      Application.put_env(:samen_core, :kms_adapter, FailingShredKms)
      Application.put_env(:samen_core, :failing_shreds, [second])
      on_exit(fn -> Application.delete_env(:samen_core, :failing_shreds) end)

      assert {:error, {:shred_failed, ^second, :boom, [^first]}} =
               Reconcile.reshred!(@repo, 3, report.reshred_digest)

      # what WAS destroyed is audited, and only that
      assert [event] = audits()
      assert event.event == "keys_reshredded"
      assert event.detail =~ "count=1"
      assert event.detail =~ first
      refute event.detail =~ second
      refute event.detail =~ third
      assert File.exists?(tomb(dir, first))
      refute File.exists?(tomb(dir, second))
      assert File.exists?(dek(dir, third))

      # the command: exit 1, naming the key that failed (two keys are left; the first of them is the failing one)
      left = Reconcile.report(@repo)
      assert left.reshred == [second, third]
      {io, lines} = io()
      assert Reconcile.command(:reshred, ["--count", "2", "--set", left.reshred_digest], io) == 1
      assert out(lines) =~ "the key of #{second} could not be shredded"
    end

    test "a store that is not healthy refuses", %{dir: dir} do
      s = resurrect(dir)
      File.write!(Path.join(dir, "master.key"), "short")

      assert {:error, {:store_not_healthy, :master_wrong_size}} = reshred!(1)
      assert File.exists?(dek(dir, s))
    end
  end

  describe "the commands" do
    defp out(lines), do: lines.() |> Enum.map_join("\n", &elem(&1, 1))

    test "report prints the state, ids only, the digest of the set and the exact command to run",
         %{dir: dir} do
      s = lost_subject(dir)
      {io, lines} = io()

      assert Reconcile.command(:report, [], io, app: "myapp") == 0
      text = out(lines)
      report = Reconcile.report(@repo)
      assert text =~ "key store: healthy"
      assert text =~ s
      refute text =~ "example.test"
      assert text =~ "set #{report.lost_digest}"

      # a key present for a subject recorded lost may be the original or one made for new data: the report says no more
      assert text =~ "it may be the original or one made for new data"
      refute text =~ ~r/restored|reverted/i

      assert text =~
               "mix myapp.kms.accept_lost_keys --count #{length(report.lost)} --set #{report.lost_digest}"

      refute text =~ "pass --count"
      # nothing to shred again: no reshred line
      refute text =~ "to shred them again"

      # an erased subject whose key came back: the report prints the exact reshred command
      resurrect(dir)
      {io2, lines2} = io()
      assert Reconcile.command(:report, [], io2, app: "myapp") == 0
      shred_report = Reconcile.report(@repo)

      assert out(lines2) =~
               "mix myapp.kms.reshred --count #{length(shred_report.reshred)} --set #{shred_report.reshred_digest}"
    end

    test "next-step lines name the release functions in the release form and the mix tasks in the mix form", %{dir: dir} do
      s = lost_subject(dir)
      release = [app: "myapp", form: :release, release: "MyApp.Release"]
      report = Reconcile.report(@repo)
      n = length(report.lost)
      line = ~s|bin/myapp eval 'MyApp.Release.kms_accept_lost_keys(["--count", "#{n}", "--set", "#{report.lost_digest}"])'|

      # the report's next step, and the refusal of a wrong count, both name the release function
      {io, lines} = io()
      assert Reconcile.command(:report, [], io, release) == 0
      assert out(lines) =~ s
      assert out(lines) =~ line
      refute out(lines) =~ "mix myapp"

      {io2, lines2} = io()
      assert Reconcile.command(:accept_lost_keys, ["--count", "#{n + 1}", "--set", report.lost_digest], io2, release) == 1
      assert out(lines2) =~ "to act on exactly this set: " <> line
      refute out(lines2) =~ "mix myapp"

      # the reshred line is the release form too
      resurrect(dir)
      shred = Reconcile.report(@repo)
      {io3, lines3} = io()
      assert Reconcile.command(:report, [], io3, release) == 0

      assert out(lines3) =~
               ~s|bin/myapp eval 'MyApp.Release.kms_reshred(["--count", "#{length(shred.reshred)}", "--set", "#{shred.reshred_digest}"])'|

      # control: without the form the same refusal names the mix task
      {io4, lines4} = io()
      assert Reconcile.command(:accept_lost_keys, ["--count", "#{n + 1}", "--set", report.lost_digest], io4, app: "myapp") == 1
      assert out(lines4) =~ "to act on exactly this set: mix myapp.kms.accept_lost_keys --count #{n} --set #{report.lost_digest}"
      refute out(lines4) =~ "bin/myapp"
    end

    test "accept_lost_keys without --count and --set, or with a wrong one, exits 1, prints the number, the digest, the ids and the command, changes nothing",
         %{dir: dir} do
      s = lost_subject(dir)
      before = rows(s)
      report = Reconcile.report(@repo)
      n = length(report.lost)
      d = report.lost_digest

      for argv <- [
            [],
            ["--count", Integer.to_string(n)],
            ["--set", d],
            ["--count", Integer.to_string(n + 1), "--set", d],
            ["--count", Integer.to_string(n), "--set", "000000000000"],
            ["--count", "abc", "--set", d],
            ["--count", "--set", d],
            ["extra"]
          ] do
        {io, lines} = io()

        assert Reconcile.command(:accept_lost_keys, argv, io, app: "myapp") == 1,
               "argv #{inspect(argv)}"

        text = out(lines)
        assert text =~ "#{n}"
        assert text =~ d
        assert text =~ "mix myapp.kms.accept_lost_keys --count #{n} --set #{d}"
        assert rows(s) == before
      end

      {io, lines} = io()

      assert Reconcile.command(
               :accept_lost_keys,
               ["--count", Integer.to_string(n + 1), "--set", d],
               io
             ) == 1

      text = out(lines)
      assert text =~ "nothing was changed"
      assert text =~ s

      {io, lines} = io()

      assert Reconcile.command(
               :accept_lost_keys,
               ["--count", Integer.to_string(n), "--set", d],
               io
             ) == 0

      assert out(lines) =~ "recorded #{n} subject key"
      assert states(s) == ["key_lost", "key_lost"]
    end

    test "reshred with a wrong or missing --count or --set exits 1 and changes nothing", %{
      dir: dir
    } do
      s = live_subject()
      backup = File.read!(dek(dir, s))
      {:ok, _} = Erasure.shred(s)
      File.write!(dek(dir, s), backup)
      File.rm!(tomb(dir, s))
      report = Reconcile.report(@repo)
      n = length(report.reshred)

      for argv <- [
            [],
            ["--count", "0", "--set", report.reshred_digest],
            ["--count", "99", "--set", report.reshred_digest],
            ["--count", Integer.to_string(n), "--set", "000000000000"]
          ] do
        {io, _} = io()
        assert Reconcile.command(:reshred, argv, io) == 1
        assert File.exists?(dek(dir, s))
      end

      {io, _} = io()

      assert Reconcile.command(
               :reshred,
               ["--count", Integer.to_string(n), "--set", report.reshred_digest],
               io
             ) == 0

      refute File.exists?(dek(dir, s))
    end
  end

  describe "consent binds the set, the run is serialized and the write is checked" do
    test "an equal count with another set changes nothing (digest mismatch); the right set acts",
         %{dir: dir} do
      a = lost_subject(dir)
      report = Reconcile.report(@repo)
      n = length(report.lost)
      before = rows(a)

      assert {:error, {:count_mismatch, ^n, digest, ids}} =
               Reconcile.accept_lost_keys!(@repo, n, "000000000000")

      assert digest == report.lost_digest
      assert a in ids
      assert rows(a) == before
      assert audits() == []

      # the same count, a set of other ids: a different digest
      assert Reconcile.digest([a]) != Reconcile.digest(["another-subject"])
      assert {:ok, %{count: ^n}} = Reconcile.accept_lost_keys!(@repo, n, report.lost_digest)
    end

    test "a second run while one holds the lock changes nothing and writes no audit event", %{
      dir: dir
    } do
      s = lost_subject(dir)
      before = rows(s)
      n = length(Reconcile.report(@repo).lost)

      {:ok, holder} =
        Postgrex.start_link(
          @repo.config()
          |> Keyword.take([
            :hostname,
            :port,
            :username,
            :password,
            :database,
            :socket_dir,
            :socket
          ])
        )

      Postgrex.query!(holder, "BEGIN", [])

      assert %{rows: [[true]]} =
               Postgrex.query!(holder, "SELECT pg_try_advisory_xact_lock(hashtext($1))", [
                 "samen_kms_reconcile"
               ])

      assert {:error, :another_run_in_progress} = accept!(n)
      assert {:error, :another_run_in_progress} = reshred!(0)
      assert rows(s) == before
      assert audits() == []

      {io, lines} = io()

      assert Reconcile.command(
               :accept_lost_keys,
               ["--count", Integer.to_string(n), "--set", Reconcile.report(@repo).lost_digest],
               io
             ) == 1

      assert out(lines) =~ "another kms command is running"

      Postgrex.query!(holder, "ROLLBACK", [])
      GenServer.stop(holder)

      # control: with the lock free the same call acts
      assert {:ok, %{count: ^n}} = accept!(n)
      assert states(s) == ["key_lost", "key_lost"]
    end

    test "a write that touches other subjects than the computed ones is rolled back", %{dir: dir} do
      a = lost_subject(dir)
      b = lost_subject(dir)
      before = rows(a) ++ rows(b)
      n = length(Reconcile.report(@repo).lost)

      # between the computation and the write one subject's rows are sealed (as a concurrent erasure would)
      seal_b = fn _report ->
        @repo.query!("UPDATE pii_vault SET state = 'shredded' WHERE subject_id = $1", [b])
        :ok
      end

      assert {:error, {:write_mismatch, _touched, _computed}} = accept!(n, after_report: seal_b)
      assert rows(a) == Enum.filter(before, &(&1.subject_id == a))
      assert states(a) == ["active", "active"]
      assert audits() == []
    end
  end

  describe "the other classes are read in pages, once each, and bounded" do
    defp resurrected_lost(dir) do
      s = lost_subject(dir)
      {:ok, _} = accept!(length(Reconcile.report(@repo).lost))
      {:ok, _} = FileBacked.generate_subject_key(s)
      s
    end

    test "recorded lost with the key present again: every subject once, not a live one, truncated at the bound",
         %{dir: dir} do
      live = live_subject()
      subjects = for _ <- 1..4, do: resurrected_lost(dir)

      report = Reconcile.report(@repo, page_size: 2)
      assert Enum.sort(report.recorded_lost_key_present) == Enum.sort(subjects)
      refute live in report.recorded_lost_key_present
      refute report.truncated?

      capped = Reconcile.report(@repo, page_size: 2, max: 1)
      assert length(capped.recorded_lost_key_present) == 1
      assert capped.truncated?
    end

    test "erased with the key back: every subject once even after two erasures, not an absent erasure that later got a key, truncated at the bound",
         %{dir: dir} do
      subjects =
        for _ <- 1..3 do
          s = live_subject()
          backup = File.read!(dek(dir, s))
          assert {:ok, _} = Erasure.shred(s)
          # a second report ("already_shredded") for the same subject
          assert {:ok, _} = Erasure.shred(s)
          File.write!(dek(dir, s), backup)
          File.rm!(tomb(dir, s))
          s
        end

      # an erasure that completed as "absent" (no vaulted data, no key) whose subject later has a key is no erased key coming back
      plain = subj()
      assert {:ok, %{report: %{outcome: "absent"}}} = Erasure.shred(plain)
      assert {:ok, _} = FileBacked.generate_subject_key(plain)

      report = Reconcile.report(@repo, page_size: 2)
      assert Enum.sort(report.reshred) == Enum.sort(subjects)
      refute plain in report.reshred
      refute report.truncated?

      capped = Reconcile.report(@repo, page_size: 2, max: 1)
      assert length(capped.reshred) == 1
      assert capped.truncated?
    end
  end

  describe "the commands name their usage, and a run needs its audit event" do
    test "a refusal for a missing or malformed argument prints the usage of that command" do
      for {task, argv, usage} <- [
            {:accept_lost_keys, [], "usage: kms.accept_lost_keys --count N --set DIGEST"},
            {:reshred, ["--count", "x"], "usage: kms.reshred --count N --set DIGEST"},
            {:report, ["extra"], "usage: kms.report"}
          ] do
        {io, lines} = io()
        assert Reconcile.command(task, argv, io) == 1
        err = for {:err, line} <- lines.(), do: line
        assert usage in err
        # the report takes no count: its usage line and refusal never ask for one
        if task == :report, do: refute(Enum.any?(err, &(&1 =~ "--count" or &1 =~ "pass")))
      end
    end

    test "when the audit event cannot be written nothing is recorded", %{dir: dir} do
      s = lost_subject(dir)
      before = rows(s)
      n = length(Reconcile.report(@repo).lost)
      @repo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_hidden")

      assert {:error, {:audit_failed, _}} = accept!(n)
      @repo.query!("ALTER TABLE aud_chain_hidden RENAME TO aud_chain")
      assert rows(s) == before

      # control: with the chain back the same call records
      assert {:ok, %{count: ^n}} = accept!(n)
    end
  end

  describe "an erasure of a subject whose rows are key_lost" do
    defp record_lost(dir) do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)
      s
    end

    test "completes, runs the arms, seals the rows, and discloses that the key was lost", %{
      dir: dir
    } do
      s = record_lost(dir)
      ciphertexts = s |> rows() |> Enum.map(& &1.ciphertext) |> Enum.sort()

      assert {:ok, %{report: report}} = Erasure.shred(s)

      assert report.outcome == "key_lost"
      assert report.vault_rows_sealed == 2
      assert states(s) == ["shredded", "shredded"]
      assert s |> rows() |> Enum.map(& &1.ciphertext) |> Enum.sort() == ciphertexts
      assert report.tiers["kms"]["state"] == "key_lost"
      assert report.tiers["kms"]["positive_tombstone"] == false
      assert report.tiers["vault"]["rows_still_active"] == 0
      assert report.tiers["derived_summaries"]["invalidation"] == "unavailable"
      assert report.tiers["derived_summaries"]["reason"] == "key_recorded_lost"

      for arm <- ~w(registered_non_pii rollups file_blobs blind_index custom_bag record_bag),
          do: assert(Map.has_key?(report.tiers, arm), arm)

      # no key and no tombstone was made
      refute File.exists?(dek(dir, s))
      refute File.exists?(tomb(dir, s))
      assert Erasure.pending(repo: @repo) |> Enum.all?(&(&1.subject_id != s))

      # the lifecycle record says it
      assert Enum.any?(
               Grants.audit_for(s, repo: @repo),
               &(&1.event == "erased" and &1.detail =~ "outcome=key_lost")
             )
    end

    test "is never reported as shredded or erased, and the report says what happened on a repeat",
         %{dir: dir} do
      s = record_lost(dir)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(s)

      refute Erasure.erased?(s, repo: @repo)
      assert Erasure.key_lost?(s, repo: @repo)
      assert %Report{outcome: "key_lost"} = Erasure.latest_report(s, repo: @repo)

      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(s)
      refute File.exists?(tomb(dir, s))
    end

    test "controls: an erasure with a live key is shredded; a subject that was never lost is not key_lost",
         %{dir: dir} do
      live = live_subject()
      assert {:ok, %{report: %{outcome: "shredded"}}} = Erasure.shred(live)
      assert Erasure.erased?(live, repo: @repo)
      refute Erasure.key_lost?(live, repo: @repo)

      # another subject's recorded loss (rows still key_lost) and another's completed key_lost erasure do not make a
      # plaintext-only subject's erasure key_lost
      still_lost = record_lost(dir)
      erased_lost = record_lost(dir)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(erased_lost)
      assert states(still_lost) == ["key_lost", "key_lost"]

      plain = subj()
      assert {:ok, %{report: %{outcome: "absent"}}} = Erasure.shred(plain)
      refute Erasure.key_lost?(plain, repo: @repo)
      assert File.exists?(Path.join(dir, "master.key"))
    end

    test "a missing key over LIVE rows is still refused (nothing was recorded lost)", %{dir: dir} do
      s = lost_subject(dir)
      assert {:error, {:kms_key_missing, 2}} = Erasure.shred(s)
      assert states(s) == ["active", "active"]
    end
  end

  describe "reading a key_lost field" do
    test "reveal answers :key_lost without touching a key, even when the subject has a new key",
         %{dir: dir} do
      s = subj()
      {:ok, token} = Vault.store_field(s, :pii_email, :emails, "kept@example.test", @repo)
      File.rm!(dek(dir, s))
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)

      assert {:error, :key_lost} = Vault.reveal(Masked.new(token, :emails), @repo)

      # a new key may now be made for the subject (new data), and the old ciphertext still is not decrypted
      assert :ok = Vault.ensure_subject_key(s, @repo)
      assert File.exists?(dek(dir, s))
      assert {:error, :key_lost} = Vault.reveal(Masked.new(token, :emails), @repo)
      assert [%{state: "key_lost"}] = rows(s)
    end

    test "per plane: clear before the loss, masked after it on every plane, no token, no failure report",
         %{dir: dir} do
      s = Ash.UUID.generate()
      secret = "lost-person@example.test"
      {:ok, token} = Vault.store_field(s, :pii_email, :emails, secret, @repo)
      record = struct(RevealPerson, %{id: s, emails: Masked.new(token, :emails)})

      # green: both planes' reference behaviour before the loss (tenant clear, impersonating operator masked)
      assert_plane_clear!(
        resolve_on_plane(record, RevealPerson, :tenant, repo: @repo).emails,
        secret
      )

      assert_plane_masked!(
        resolve_on_plane(record, RevealPerson, :operator, repo: @repo).emails,
        secret
      )

      File.rm!(dek(dir, s))
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)
      # new data makes a new key: the old row must still not be read under it
      :ok = Vault.ensure_subject_key(s, @repo)

      log =
        capture_log(fn ->
          tenant = resolve_on_plane(record, RevealPerson, :tenant, repo: @repo).emails
          operator = resolve_on_plane(record, RevealPerson, :operator, repo: @repo).emails

          # red: masked, never the plaintext, never a vt_ token
          assert_plane_masked!(tenant, secret)
          assert_plane_masked!(operator, secret)
        end)

      # a fact about the data is not a failed read
      refute log =~ "pii_resolution_reveal"

      # sabotage twin: the scan is refutable
      assert_leak_detected!("<p>#{secret}</p>", secret)
    end
  end

  describe "an erasure of a subject recorded lost that has newer data under a new key" do
    test "tombstones the new key, seals every row and still says rows were under a key recorded lost",
         %{dir: dir} do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)

      # the app writes new data: a new key is made for the subject, the recorded rows stay key_lost
      assert :ok = Vault.ensure_subject_key(s, @repo)
      {:ok, _} = Vault.store_field(s, :pii_email, :emails, "new@example.test", @repo)
      assert states(s) == ["active", "key_lost", "key_lost"]
      assert File.exists?(dek(dir, s))

      assert {:ok, %{report: report}} = Erasure.shred(s)

      assert report.outcome == "key_lost"
      assert report.vault_rows_sealed == 3
      assert states(s) == ["shredded", "shredded", "shredded"]
      # both facts: the new key was destroyed, and 2 rows were under a key recorded lost
      assert report.tiers["kms"]["state"] == "shredded"
      assert report.tiers["kms"]["positive_tombstone"] == true
      assert report.tiers["kms"]["key_lost_rows"] == 2
      assert File.exists?(tomb(dir, s))
      refute File.exists?(dek(dir, s))

      # the derived-summary disclosure says what is true: withdrawn for the key that exists, not for the lost one
      assert report.tiers["derived_summaries"]["invalidation"] == "partial"
      assert report.tiers["derived_summaries"]["reason"] == "key_recorded_lost"

      # not "erased" in the sense of destroyed by this system; the oracle's attestation is the named non-pass
      refute Erasure.erased?(s, repo: @repo)
      assert Erasure.key_lost?(s, repo: @repo)
      found = findings(s)

      assert [%{detail: detail}] =
               Enum.filter(found, &(&1.severity == :violation and &1.subject == s))

      assert detail =~ "2 of its vault row(s) were under that key"

      refute Enum.any?(
               found,
               &(&1.severity == :pass and &1.detail =~ ~r/POSITIVE :shredded tombstone/)
             )
    end

    test "a second and a third erasure keep the disclosure: still key_lost, never erased, still the named non-pass",
         %{dir: dir} do
      s = lost_subject(dir)
      {:ok, _} = accept!(length(Reconcile.report(@repo).lost))
      assert :ok = Vault.ensure_subject_key(s, @repo)
      {:ok, _} = Vault.store_field(s, :pii_email, :emails, "new@example.test", @repo)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(s)

      for _repeat <- 1..2 do
        # no row is key_lost any more (all are sealed): the earlier report is what says so
        assert {:ok, %{report: report}} = Erasure.shred(s)
        assert report.outcome == "key_lost"
        assert Erasure.key_lost?(s, repo: @repo)
        refute Erasure.erased?(s, repo: @repo)

        assert [%{detail: detail}] =
                 Enum.filter(findings(s), &(&1.severity == :violation and &1.subject == s))

        assert detail =~ "key recorded lost"
      end
    end

    test "a later report of another outcome (written before repeat erasures kept the disclosure) does not hide the earlier key_lost one",
         %{dir: dir} do
      s = lost_subject(dir)
      {:ok, _} = accept!(length(Reconcile.report(@repo).lost))
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(s)

      # a report row of a repeat erasure that said "already_shredded", newer than the key_lost one
      @repo.insert!(%Report{
        subject_id: s,
        outcome: "already_shredded",
        tiers: %{},
        recorded_at: DateTime.add(DateTime.utc_now(), 60, :second)
      })

      assert %Report{outcome: "already_shredded"} = Erasure.latest_report(s, repo: @repo)

      assert Erasure.key_lost?(s, repo: @repo)
      refute Erasure.erased?(s, repo: @repo)

      assert Enum.any?(
               findings(s),
               &(&1.severity == :violation and &1.subject == s and
                   &1.detail =~ "key recorded lost")
             )
    end

    test "control: a subject with no recorded rows and a new key is shredded, with no key_lost_rows",
         %{dir: _dir} do
      s = live_subject()
      assert {:ok, %{report: report}} = Erasure.shred(s)
      assert report.outcome == "shredded"
      refute Map.has_key?(report.tiers["kms"], "key_lost_rows")
      assert report.tiers["derived_summaries"]["invalidation"] == "performed"
      assert Erasure.erased?(s, repo: @repo)
    end
  end

  describe "a key file that comes back after an erasure" do
    test "an erasure that completed as key_lost, with the ORIGINAL key restored: listed, never read, takes no new data, re-shredded on the count",
         %{dir: dir} do
      s = subj()
      {:ok, token} = Vault.store_field(s, :pii_email, :emails, "original@example.test", @repo)
      original = File.read!(dek(dir, s))
      File.rm!(dek(dir, s))
      {:ok, _} = accept!(1)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(s)

      # a restored backup brings the original key file back
      File.write!(dek(dir, s), original)

      report = Reconcile.report(@repo)
      assert s in report.reshred

      # the sealed row is not read, whatever the store answers
      assert {:error, :shredded} = Vault.reveal(Masked.new(token, :emails), @repo)

      # a write for the erased subject is refused as a tombstoned subject's is, and no row is made
      assert {:error, :shredded} =
               Vault.store_field(s, :pii_email, :emails, "again@example.test", @repo)

      assert [_one_row] = rows(s)

      n = length(report.reshred)
      assert {:ok, %{subjects: done}} = reshred!(n)
      assert s in done
      assert File.exists?(tomb(dir, s))
      refute File.exists?(dek(dir, s))

      assert {:error, :shredded} =
               Vault.store_field(s, :pii_email, :emails, "again@example.test", @repo)
    end

    test "an erasure that completed as shredded, with its key restored: the sealed row is not read and no new data is taken",
         %{dir: dir} do
      s = live_subject()
      [%{token: token}] = rows(s)
      backup = File.read!(dek(dir, s))
      assert {:ok, %{report: %{outcome: "shredded"}}} = Erasure.shred(s)
      File.write!(dek(dir, s), backup)
      File.rm!(tomb(dir, s))

      assert {:error, :shredded} = Vault.reveal(Masked.new(token, :emails), @repo)

      assert {:error, :shredded} =
               Vault.store_field(s, :pii_email, :emails, "x@example.test", @repo)

      assert {:error, :subject_mismatch} =
               Vault.reveal(Masked.new(token, :emails), @repo, subject_id: "someone-else")
    end

    test "a subject erased with no vault rows takes no new data when its key file is back, through both writers",
         %{dir: dir} do
      s = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)
      original = File.read!(dek(dir, s))
      assert {:ok, %{report: %{outcome: "shredded"}}} = Erasure.shred(s)
      assert rows(s) == []
      assert Vault.vault_state(s, @repo) == :none

      # a restored key directory: the key file is back, the tombstone is not
      File.write!(dek(dir, s), original)
      File.rm!(tomb(dir, s))

      assert {:error, :shredded} =
               Vault.store_field(s, :pii_email, :emails, "x@example.test", @repo)

      # the path `Vault.Change` uses
      assert {:error, :shredded} =
               Vault.store_fields(s, :pii_email, [{:emails, "x@example.test"}], @repo)

      assert rows(s) == []
      assert s in Reconcile.report(@repo).reshred
    end

    test "store_fields refuses a sealed subject (rows left) and takes a live one", %{dir: dir} do
      s = resurrect(dir)

      assert {:error, :shredded} =
               Vault.store_fields(s, :pii_email, [{:emails, "y@example.test"}], @repo)

      live = live_subject()

      assert {:ok, %{emails: _token}} =
               Vault.store_fields(live, :pii_email, [{:emails, "z@example.test"}], @repo)
    end

    test "controls: a live subject with its key reads and takes new data", %{dir: _dir} do
      s = subj()
      {:ok, token} = Vault.store_field(s, :pii_email, :emails, "alive@example.test", @repo)
      assert {:ok, "alive@example.test"} = Vault.reveal(Masked.new(token, :emails), @repo)
      assert {:ok, _} = Vault.store_field(s, :pii_email, :emails, "alive2@example.test", @repo)
    end
  end

  describe "the oracle's decrypt probes try the key on a sealed row" do
    test "a sealed row whose original key is back is a leak for both probes; a sealed row with no key is clean",
         %{dir: dir} do
      s = resurrect(dir)

      # the original key file is back: the ciphertext of the sealed row decrypts, and the oracle must say so
      assert {:leaks, [_ | _]} = Vault.scan_no_plaintext(s, @repo)
      assert {:leaks, [_ | _]} = Vault.scan_pitr_key_absent(s, @repo)

      # control: after the key is shredded again nothing decrypts
      assert {:ok, _} = reshred!(1)
      assert {:ok, :no_plaintext} = Vault.scan_no_plaintext(s, @repo)
      assert {:ok, :key_absent} = Vault.scan_pitr_key_absent(s, @repo)
    end

    test "the probe's option is not reachable from a reveal caller: reveal/3 ignores it and still refuses the sealed row",
         %{dir: dir} do
      s = resurrect(dir)
      [%{token: token} | _] = rows(s)
      assert {:error, :shredded} = Vault.reveal(Masked.new(token, :emails), @repo, probe: true)

      assert {:error, :shredded} =
               Vault.reveal(Masked.new(token, :emails), @repo, skip_state: true)
    end

    test "the state-skipping read is private to the vault module: it is not an exported function" do
      for arity <- 5..7, do: refute(function_exported?(Samen.Vault, :reveal_token, arity))

      refute Enum.any?(Samen.Vault.__info__(:functions), fn {name, _} -> name == :reveal_token end)
    end
  end

  describe "a store that is not there is unknown, in every environment" do
    test "a development store with no master.key and no subjects/ lists nothing and accept refuses",
         %{dir: dir} do
      {:ok, _} = Vault.store_field(subj(), :pii_email, :emails, "orphan@example.test", @repo)
      File.rm_rf!(dir)
      File.mkdir_p!(dir)

      # `store_status/0` calls this healthy (a development store is created by its first use) and attest says :absent
      assert :ok = Samen.Kms.store_status()
      report = Reconcile.report(@repo)
      assert report.store == {:error, :store_missing}
      assert report.lost == []
      assert {:error, {:store_not_healthy, :store_missing}} = accept!(0)
      assert {:error, {:store_not_healthy, :store_missing}} = reshred!(0)
      refute File.exists?(Path.join(dir, "master.key"))
    end

    test "a production reader with subjects/ missing is unknown (the store's own refusal), not every key lost",
         %{dir: dir} do
      lost_subject(dir)
      File.rm_rf!(Path.join(dir, "subjects"))

      report = Reconcile.report(@repo, env_reader: fn -> :prod end)
      assert report.store == {:error, :subjects_missing}
      assert report.lost == []
    end

    test "the presence of the store is asked with the environment reader the report was given", %{
      dir: _dir
    } do
      defmodule PresenceKms do
        @moduledoc false
        defdelegate attest(s), to: Samen.Kms.FileBacked
        def store_status, do: :ok
        # present only for a production reader
        def store_present?(env_reader), do: env_reader.() == :prod
      end

      Application.put_env(:samen_core, :kms_adapter, PresenceKms)
      assert Reconcile.report(@repo, env_reader: fn -> :prod end).store == :ok
      assert Reconcile.report(@repo, env_reader: fn -> :dev end).store == {:error, :store_missing}
    end

    test "an adapter that is not a module is no store to ask about presence (and never raises)" do
      Application.put_env(:samen_core, :kms_adapter, {:not, :a_module})
      assert Reconcile.report(@repo).store == :ok
      Application.put_env(:samen_core, :kms_adapter, :no_such_adapter_module)
      assert Reconcile.report(@repo).store == :ok
    end

    test "control: a present store lists the lost subject", %{dir: dir} do
      s = lost_subject(dir)
      assert %{store: :ok, lost: lost} = Reconcile.report(@repo)
      assert s in lost
    end
  end

  describe "other readers of a key_lost value" do
    defmodule HookRepo do
      @moduledoc false
      def get_by(_module, id: id), do: Process.get(:hook_endpoints, %{}) |> Map.get(id)
    end

    defmodule HookVault do
      @moduledoc false
      def reveal(_masked, _repo, _opts), do: {:error, Process.get(:hook_reveal_error, :key_lost)}
    end

    defp hook_job(reveal_error) do
      id = Ecto.UUID.generate()
      Process.put(:hook_reveal_error, reveal_error)

      Process.put(:hook_endpoints, %{
        id => %{
          id: id,
          url: "https://hook.example.test/h",
          signing_secret: Masked.new("vt_hook", :signing_secret)
        }
      })

      Application.put_env(:samen_core, :vault_module, HookVault)

      Application.put_env(:samen_core, Samen.Egress.Guard,
        resolver: Samen.Egress.Guard.Resolver.Test,
        resolver_map: %{"hook.example.test" => {93, 184, 216, 34}}
      )

      on_exit(fn ->
        Application.delete_env(:samen_core, :vault_module)
        Application.delete_env(:samen_core, Samen.Egress.Guard)
      end)

      %Oban.Job{
        args: %{
          "endpoint_id" => id,
          "idempotency_key" => Ecto.UUID.generate(),
          "event_type" => "invoice.created",
          "body" => ~s({"id":"abc"}),
          "org_id" => Ecto.UUID.generate(),
          "repo" => inspect(HookRepo)
        }
      }
    end

    test "webhook delivery discards a signing secret whose key was recorded lost (no retry), like a shredded one" do
      assert {:discard, reason} = Samen.Webhook.DeliveryWorker.perform(hook_job(:key_lost))
      assert reason =~ "key recorded lost"
      refute reason =~ "shredded"
    end

    test "control: a failure that is not a fact about the data is still retried" do
      assert {:error, :unavailable} = Samen.Webhook.DeliveryWorker.perform(hook_job(:unavailable))
    end

    test "a data-subject export shows a key_lost value with its own sentinel, not [shredded]", %{
      dir: dir
    } do
      org = Ecto.UUID.generate()
      s = lost_subject(dir, SamenCore.Support.DsarSubject.insert!(org))
      {:ok, _} = accept!(length(Reconcile.report(@repo).lost))

      assert {:ok, bundle} =
               Samen.Dsar.export_subject(s, repo: @repo, plane: :tenant, org_id: org)

      values = Enum.map(bundle.personal_data, & &1.value)
      assert values == ["[key lost]", "[key lost]"]
      refute "[shredded]" in values

      # control: a shredded subject keeps its own sentinel
      shredded = live_subject(SamenCore.Support.DsarSubject.insert!(org))
      {:ok, _} = Erasure.shred(shredded)

      assert {:ok, other} =
               Samen.Dsar.export_subject(shredded, repo: @repo, plane: :tenant, org_id: org)

      assert Enum.map(other.personal_data, & &1.value) == ["[shredded]"]
    end
  end

  describe "the destruction oracle's key attestation" do
    alias Samen.NoPlaintextPii.Context
    alias Samen.NoPlaintextPii.Tiers.PostShred.KmsAttestation

    defp findings(s),
      do: KmsAttestation.check(Context.build(repo: @repo, subject_id: s, resources: []))

    test "a subject erased as key_lost is a named non-pass: no pass says the key was destroyed",
         %{dir: dir} do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(s)

      found = findings(s)
      violations = Enum.filter(found, &(&1.severity == :violation))
      assert [%{detail: detail}] = Enum.filter(violations, &(&1.subject == s))
      assert detail =~ "key recorded lost on #{Date.utc_today()}"
      assert detail =~ "not destroyed by this system"

      # nothing in the findings attests a destroyed key or a tombstone
      refute Enum.any?(
               found,
               &(&1.severity == :pass and &1.detail =~ ~r/tombstone|destroyed|GONE/)
             )
    end

    test "control: a shredded subject still passes on a positive tombstone and a gone key" do
      s = live_subject()
      assert {:ok, %{report: %{outcome: "shredded"}}} = Erasure.shred(s)

      found = findings(s)

      assert Enum.any?(
               found,
               &(&1.severity == :pass and &1.detail =~ "POSITIVE :shredded tombstone")
             )

      assert Enum.any?(found, &(&1.severity == :pass and &1.detail =~ "GONE"))
      refute Enum.any?(found, &(&1.severity == :violation and &1.subject == s))
    end

    test "control: a subject with no erasure and no key is still the :absent violation" do
      s = subj()
      found = findings(s)
      assert Enum.any?(found, &(&1.severity == :violation and &1.detail =~ ":absent == FAIL"))
    end
  end

  describe "a recorded loss is shown" do
    alias Samen.Schema.Status

    # the count is read by a reader that reports which process read it and with which options
    defmodule CountReader do
      @moduledoc false
      def recorded_lost_count(_repo, opts) do
        send(
          Application.fetch_env!(:samen_core, :recorded_lost_test_pid),
          {:read_by, self(), opts}
        )

        Application.fetch_env!(:samen_core, :recorded_lost_test_count)
      end
    end

    defp use_reader(count) do
      Samen.Kms.RecordedLost.await_idle()
      Samen.Kms.RecordedLost.reset(@repo)
      Application.put_env(:samen_core, :recorded_lost_test_pid, self())
      Application.put_env(:samen_core, :recorded_lost_test_count, count)
      Application.put_env(:samen_core, :recorded_lost_reader, CountReader)

      # a blocked reader must not be killed by a clock: the deadline is large here, and tested on its own below
      Application.put_env(:samen_core, :recorded_lost_deadline_ms, 60_000)

      on_exit(fn ->
        Application.delete_env(:samen_core, :recorded_lost_reader)
        Application.delete_env(:samen_core, :recorded_lost_deadline_ms)
        Application.delete_env(:samen_core, :recorded_lost_test_pid)
        Application.delete_env(:samen_core, :recorded_lost_test_count)
        Samen.Kms.RecordedLost.reset(@repo)
      end)
    end

    # `Status.checked/3` returns at once; the read happens in a child of the refresh supervisor, with a statement timeout
    defp boot_check do
      assert {:ok, _} = Status.checked({:ok, self()}, @repo, true)
      assert_receive {:read_by, reader, opts}
      refute reader == self()
      assert opts[:statement_timeout_ms] > 0
      Samen.Kms.RecordedLost.await_idle()
    end

    defp record_one(dir) do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = accept!(n)
      s
    end

    test "mix samen.doctor --db has a row with the number; none before any loss", %{dir: dir} do
      before = Mix.Tasks.Samen.Doctor.report(repo: @repo)
      refute Enum.any?(before, &(&1.plane == "kms_recorded_lost"))

      record_one(dir)
      n = Vault.recorded_lost_count(@repo)
      assert n >= 1

      row =
        Mix.Tasks.Samen.Doctor.report(repo: @repo)
        |> Enum.find(&(&1.plane == "kms_recorded_lost"))

      assert row.status == "#{n} subject keys recorded lost"
      # config-only report (no repo) never reads the database
      refute Enum.any?(Mix.Tasks.Samen.Doctor.report(), &(&1.plane == "kms_recorded_lost"))
    end

    test "the start-up check returns at once and logs one line with the count from a supervised child, never an id; no line before any loss",
         %{dir: dir} do
      use_reader(0)
      quiet = capture_log(fn -> boot_check() end)
      refute quiet =~ "recorded lost"

      s = record_one(dir)

      # ten: a count that is not a suffix of another number ("11 subject keys" would contain "1 subject keys")
      use_reader(10)

      log = capture_log(fn -> boot_check() end)
      assert log =~ ~r/\[Samen\.Kms\] 10 subject keys recorded lost/
      refute log =~ s
      assert length(Regex.scan(~r/recorded lost/, log)) == 1
    end

    defmodule BlockedCountReader do
      @moduledoc false
      def recorded_lost_count(_repo, opts) do
        send(
          Application.fetch_env!(:samen_core, :recorded_lost_test_pid),
          {:read_by, self(), opts}
        )

        receive do
          :release -> 5
        end
      end
    end

    @tag timeout: 5_000
    test "the start-up check does not wait for the count: it returns while the read is blocked and nothing is cached yet" do
      use_reader(0)
      Application.put_env(:samen_core, :recorded_lost_reader, BlockedCountReader)

      assert {:ok, _} = Status.checked({:ok, self()}, @repo, true)
      assert_receive {:read_by, reader, _opts}
      refute reader == self()
      # the read has not answered: the boot did not wait for it
      assert Samen.Kms.RecordedLost.read(@repo) == :not_read

      send(reader, :release)
      Samen.Kms.RecordedLost.await_idle()
      assert Samen.Kms.RecordedLost.read(@repo) == {:ok, 5}
    end

    test "a fresh cached count is served without a read; a stale one is served and refreshed in the background" do
      use_reader(2)
      assert Samen.Kms.RecordedLost.refresh(@repo) == {:ok, 2}
      assert_receive {:read_by, _, _}

      # fresh: no read is asked for
      assert Samen.Kms.RecordedLost.read(@repo) == {:ok, 2}
      Samen.Kms.RecordedLost.await_idle()
      refute_receive {:read_by, _, _}, 0

      # stale: the old value is served, and a refresh runs
      cell = :persistent_term.get({Samen.Kms.RecordedLost, @repo})
      :atomics.put(cell, 2, 1)
      :atomics.put(cell, 1, System.monotonic_time(:millisecond) - 61_000)

      assert Samen.Kms.RecordedLost.read(@repo) == {:ok, 1}
      assert_receive {:read_by, reader, _}
      refute reader == self()
      Samen.Kms.RecordedLost.await_idle()
      assert Samen.Kms.RecordedLost.read(@repo) == {:ok, 2}
    end

    test "the cache is mutated in place: the persistent term holding it is put once, not on every refresh" do
      use_reader(2)
      Samen.Kms.RecordedLost.refresh(@repo)
      first = :persistent_term.get({Samen.Kms.RecordedLost, @repo})
      Samen.Kms.RecordedLost.refresh(@repo)
      Samen.Kms.RecordedLost.refresh(@repo)

      assert :persistent_term.get({Samen.Kms.RecordedLost, @repo}) === first
      assert Samen.Kms.RecordedLost.read(@repo) == {:ok, 2}
    end

    @tag timeout: 5_000
    test "the start-up line is written by the refresh a probe started, when that one holds the single slot",
         %{dir: dir} do
      use_reader(0)
      Application.put_env(:samen_core, :recorded_lost_reader, BlockedCountReader)
      s = record_one(dir)

      # a probe asks for a refresh first; it holds the one slot, blocked
      assert Samen.Kms.RecordedLost.read(@repo) == :not_read
      assert_receive {:read_by, reader, _}

      log =
        capture_log(fn ->
          # the boot asks for its line while the slot is taken: it is not dropped
          assert {:ok, _} = Status.checked({:ok, self()}, @repo, true)
          send(reader, :release)
          Samen.Kms.RecordedLost.await_idle()
          # a later refresh does not write it again
          Samen.Kms.RecordedLost.refresh(@repo, reader: CountReader)
        end)

      assert length(Regex.scan(~r/5 subject keys recorded lost/, log)) == 1
      refute log =~ s
    end

    @tag timeout: 5_000
    test "a reset joins a refresh that is running: the count that refresh read is not remembered after the reset" do
      use_reader(0)
      Application.put_env(:samen_core, :recorded_lost_reader, BlockedCountReader)
      assert Samen.Kms.RecordedLost.read(@repo) == :not_read
      assert_receive {:read_by, reader, _}

      reset = Task.async(fn -> Samen.Kms.RecordedLost.reset(@repo) end)
      send(reader, :release)
      assert Task.await(reset) == :ok
      refute Process.alive?(reader)
      assert :atomics.get(:persistent_term.get({Samen.Kms.RecordedLost, @repo}), 3) == 0

      # control: the same refresh with no reset after it is remembered
      Samen.Kms.RecordedLost.refresh_async(@repo)
      assert_receive {:read_by, reader, _}
      send(reader, :release)
      Samen.Kms.RecordedLost.await_idle()
      assert Samen.Kms.RecordedLost.read(@repo) == {:ok, 5}
    end

    test "the refresh deadline works: a blocked read is cut off at the deadline and reads as unknown (no sleeping)" do
      use_reader(0)
      Application.put_env(:samen_core, :recorded_lost_reader, BlockedCountReader)
      Application.put_env(:samen_core, :recorded_lost_deadline_ms, 1)

      assert Samen.Kms.RecordedLost.refresh(@repo) == :failed
      assert Samen.Kms.RecordedLost.read(@repo) == :failed
      # the blocked reader was killed, not left holding the slot
      assert_receive {:read_by, reader, _}
      refute Process.alive?(reader)
    end

    test "the statement timeout is applied by the server and does not outlive the read", %{
      dir: _dir
    } do
      before = @repo.query!("SHOW statement_timeout").rows

      {:ok, holder} =
        Postgrex.start_link(
          @repo.config()
          |> Keyword.take([
            :hostname,
            :port,
            :username,
            :password,
            :database,
            :socket_dir,
            :socket
          ])
        )

      Postgrex.query!(holder, "BEGIN", [])
      Postgrex.query!(holder, "LOCK TABLE pii_vault IN ACCESS EXCLUSIVE MODE", [])

      # the read waits on the lock held by another connection; the server cancels it at the statement timeout
      assert_raise Postgrex.Error, ~r/statement timeout/, fn ->
        Vault.recorded_lost_count(@repo, statement_timeout_ms: 50)
      end

      Postgrex.query!(holder, "ROLLBACK", [])
      GenServer.stop(holder)

      # a failed read and a good read both leave the session as they found it
      assert @repo.query!("SHOW statement_timeout").rows == before
      assert is_integer(Vault.recorded_lost_count(@repo, statement_timeout_ms: 400))
      assert @repo.query!("SHOW statement_timeout").rows == before
    end

    test "the count is of subjects, not rows", %{dir: dir} do
      before = Vault.recorded_lost_count(@repo)
      record_one(dir)
      assert Vault.recorded_lost_count(@repo) == before + 1
    end
  end
end
