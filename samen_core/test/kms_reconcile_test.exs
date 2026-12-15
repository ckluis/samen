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
  defp lost_subject(dir) do
    s = subj()
    {:ok, _} = Vault.store_field(s, :pii_email, :emails, "a@example.test", @repo)
    {:ok, _} = Vault.store_field(s, :pii_name, :full_name, "Alice Anders", @repo)
    File.rm!(dek(dir, s))
    s
  end

  defp live_subject do
    s = subj()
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
        assert {:error, {:count_mismatch, ^computed, ids}} =
                 Reconcile.accept_lost_keys!(@repo, wrong)

        assert a in ids and b in ids
      end

      assert rows(a) ++ rows(b) == before
      assert audits() == []

      # positive control: the same call with the computed number acts
      assert {:ok, %{count: ^computed}} = Reconcile.accept_lost_keys!(@repo, computed)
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

      assert {:ok, %{count: ^n, subjects: ids}} = Reconcile.accept_lost_keys!(@repo, n)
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
      assert {:ok, %{count: ^n}} = Reconcile.accept_lost_keys!(@repo, n)
      snapshot = rows(s)
      events = length(audits())

      assert {:ok, %{count: 0, subjects: []}} = Reconcile.accept_lost_keys!(@repo, 0)
      assert {:error, {:count_mismatch, 0, []}} = Reconcile.accept_lost_keys!(@repo, 1)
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
               Reconcile.accept_lost_keys!(@repo, 1)

      assert {:error, {:store_not_healthy, :master_wrong_size}} =
               Reconcile.accept_lost_keys!(@repo, 0)

      assert rows(s) == before
      assert audits() == []
    end

    test "refuses while a subject's key cannot be told from absent, and changes nothing", %{
      dir: dir
    } do
      s = lost_subject(dir)
      File.mkdir_p!(dek(dir, s))
      before = rows(s)

      assert {:error, {:store_unreadable, 1}} = Reconcile.accept_lost_keys!(@repo, 0)
      assert rows(s) == before
    end

    test "a recorded-lost subject whose key file is back is its own class and nothing acts on it",
         %{dir: dir} do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, n)
      assert {:ok, _} = FileBacked.generate_subject_key(s)

      report = Reconcile.report(@repo)
      assert s in report.recorded_lost_key_present
      refute s in report.lost
      refute s in report.reshred

      snapshot = rows(s)
      assert {:ok, %{count: 0}} = Reconcile.accept_lost_keys!(@repo, 0)
      assert {:ok, %{count: 0}} = Reconcile.reshred!(@repo, 0)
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

      assert {:error, {:count_mismatch, ^n, ids}} = Reconcile.reshred!(@repo, n + 1)
      assert s in ids
      assert File.exists?(dek(dir, s))
      refute File.exists?(tomb(dir, s))
      assert audits() == []

      assert {:ok, %{count: ^n, subjects: done}} = Reconcile.reshred!(@repo, n)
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
      assert {:ok, %{count: 0}} = Reconcile.reshred!(@repo, 0)
      assert length(audits()) == 1
    end

    test "a store that is not healthy refuses", %{dir: dir} do
      s = resurrect(dir)
      File.write!(Path.join(dir, "master.key"), "short")

      assert {:error, {:store_not_healthy, :master_wrong_size}} = Reconcile.reshred!(@repo, 1)
      assert File.exists?(dek(dir, s))
    end
  end

  describe "the commands" do
    test "report prints the state and exits 0; ids only", %{dir: dir} do
      s = lost_subject(dir)
      {io, lines} = io()

      assert Reconcile.command(:report, [], io) == 0
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "key store: healthy"
      assert text =~ s
      refute text =~ "example.test"
    end

    test "accept_lost_keys without --count, or with a wrong one, exits 1, prints the computed number and the ids, changes nothing",
         %{dir: dir} do
      s = lost_subject(dir)
      before = rows(s)
      n = length(Reconcile.report(@repo).lost)

      for argv <- [
            [],
            ["--count", Integer.to_string(n + 1)],
            ["--count", "abc"],
            ["--count"],
            ["--count", "-1"],
            ["extra"]
          ] do
        {io, lines} = io()
        assert Reconcile.command(:accept_lost_keys, argv, io) == 1, "argv #{inspect(argv)}"
        text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
        assert text =~ "#{n}"
        assert rows(s) == before
      end

      {io, lines} = io()
      assert Reconcile.command(:accept_lost_keys, ["--count", Integer.to_string(n + 1)], io) == 1
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "nothing was changed"
      assert text =~ s

      {io, lines} = io()
      assert Reconcile.command(:accept_lost_keys, ["--count", Integer.to_string(n)], io) == 0
      assert lines.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "recorded #{n} subject key"
      assert states(s) == ["key_lost", "key_lost"]
    end

    test "reshred with a wrong or missing --count exits 1 and changes nothing", %{dir: dir} do
      s = live_subject()
      backup = File.read!(dek(dir, s))
      {:ok, _} = Erasure.shred(s)
      File.write!(dek(dir, s), backup)
      File.rm!(tomb(dir, s))

      for argv <- [[], ["--count", "0"], ["--count", "99"]] do
        {io, _} = io()
        assert Reconcile.command(:reshred, argv, io) == 1
        assert File.exists?(dek(dir, s))
      end

      {io, _} = io()
      n = length(Reconcile.report(@repo).reshred)
      assert Reconcile.command(:reshred, ["--count", Integer.to_string(n)], io) == 0
      refute File.exists?(dek(dir, s))
    end
  end

  describe "the other classes are read in pages, once each, and bounded" do
    defp resurrected_lost(dir) do
      s = lost_subject(dir)
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, length(Reconcile.report(@repo).lost))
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

    test "erased with the key back: every subject once even after two erasures, not a key_lost erasure whose key came back, truncated at the bound",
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

      # an erasure that completed as key_lost, whose key then came back, is not a shredded erasure
      lost = record_lost(dir)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(lost)
      assert {:ok, _} = FileBacked.generate_subject_key(lost)

      report = Reconcile.report(@repo, page_size: 2)
      assert Enum.sort(report.reshred) == Enum.sort(subjects)
      refute lost in report.reshred
      refute report.truncated?

      capped = Reconcile.report(@repo, page_size: 2, max: 1)
      assert length(capped.reshred) == 1
      assert capped.truncated?
    end
  end

  describe "the commands name their usage, and a run needs its audit event" do
    test "a refusal for a missing or malformed argument prints the usage of that command" do
      for {task, argv, usage} <- [
            {:accept_lost_keys, [], "usage: kms.accept_lost_keys --count N"},
            {:reshred, ["--count", "x"], "usage: kms.reshred --count N"},
            {:report, ["extra"], "usage: kms.report"}
          ] do
        {io, lines} = io()
        assert Reconcile.command(task, argv, io) == 1
        err = for {:err, line} <- lines.(), do: line
        assert usage in err
        refute Enum.any?(err, &(&1 =~ "usage: kms.report --count"))
      end
    end

    test "when the audit event cannot be written nothing is recorded", %{dir: dir} do
      s = lost_subject(dir)
      before = rows(s)
      n = length(Reconcile.report(@repo).lost)
      @repo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_hidden")

      assert {:error, {:audit_failed, _}} = Reconcile.accept_lost_keys!(@repo, n)
      @repo.query!("ALTER TABLE aud_chain_hidden RENAME TO aud_chain")
      assert rows(s) == before

      # control: with the chain back the same call records
      assert {:ok, %{count: ^n}} = Reconcile.accept_lost_keys!(@repo, n)
    end
  end

  describe "an erasure of a subject whose rows are key_lost" do
    defp record_lost(dir) do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, n)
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
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, n)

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
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, n)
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

  describe "the destruction oracle's key attestation" do
    alias Samen.NoPlaintextPii.Context
    alias Samen.NoPlaintextPii.Tiers.PostShred.KmsAttestation

    defp findings(s),
      do: KmsAttestation.check(Context.build(repo: @repo, subject_id: s, resources: []))

    test "a subject erased as key_lost is a named non-pass: no pass says the key was destroyed",
         %{dir: dir} do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, n)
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

    defp record_one(dir) do
      s = lost_subject(dir)
      n = length(Reconcile.report(@repo).lost)
      {:ok, _} = Reconcile.accept_lost_keys!(@repo, n)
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

    test "the start-up check logs one line with the count, never an id; no line before any loss",
         %{dir: dir} do
      quiet = capture_log(fn -> assert {:ok, _} = Status.checked({:ok, self()}, @repo, true) end)
      refute quiet =~ "recorded lost"

      s = record_one(dir)
      n = Vault.recorded_lost_count(@repo)

      log = capture_log(fn -> assert {:ok, _} = Status.checked({:ok, self()}, @repo, true) end)
      assert log =~ "#{n} subject keys recorded lost"
      refute log =~ s
      assert length(Regex.scan(~r/recorded lost/, log)) == 1
    end

    test "the count is of subjects, not rows", %{dir: dir} do
      before = Vault.recorded_lost_count(@repo)
      record_one(dir)
      assert Vault.recorded_lost_count(@repo) == before + 1
    end
  end
end
