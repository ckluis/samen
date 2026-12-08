defmodule Samen.KmsFileBackedWriteTest do
  @moduledoc """
  The key store creates a subject's key once and never replaces it; a key and a tombstone are written whole, with
  owner-only access; an erased subject never gets a new key.

  Each rule has a test that observes it and a control that shows the observation could have gone the other way
  (a different subject gets a different key; a different subject is unaffected by an erasure). Fixture directories
  live under the build path; the tests name no listing order and no checkout location. The concurrency tests run
  real processes against the file system at the same moment, several rounds each.
  """
  use ExUnit.Case, async: false

  import Bitwise

  alias Samen.Kms.FileBacked
  alias Samen.Kms.InMemory
  alias Samen.Kms.KeyDir

  @base Path.join(Mix.Project.build_path(), "kms_file_backed_write_test")
  @creators 16
  @rounds 5

  setup do
    parent = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o755)
    saved = Application.get_env(:samen_core, :kms_key_dir)
    FileBacked.simulate_outage(false)

    on_exit(fn ->
      if saved,
        do: Application.put_env(:samen_core, :kms_key_dir, saved),
        else: Application.delete_env(:samen_core, :kms_key_dir)

      File.rm_rf!(parent)
    end)

    {:ok, parent: parent}
  end

  defp new_store(parent) do
    dir = Path.join(parent, "keys#{System.unique_integer([:positive])}")
    Application.put_env(:samen_core, :kms_key_dir, dir)
    :ok = FileBacked.init!()
    dir
  end

  defp subj, do: "wr-#{System.unique_integer([:positive])}"
  defp subjects(dir), do: Path.join(dir, "subjects")
  defp dek(dir, s), do: Path.join(subjects(dir), s <> ".dek")
  defp tomb(dir, s), do: Path.join(subjects(dir), s <> ".tombstone")
  defp mode(path), do: File.stat!(path).mode &&& 0o7777
  defp leftovers(dir, s), do: subjects(dir) |> File.ls!() |> Enum.filter(&String.starts_with?(&1, s <> "."))

  # Run `fun` in `n` processes that all start at the same moment.
  defp at_once(n, fun) do
    parent = self()

    pids =
      for i <- 1..n do
        spawn_link(fn ->
          receive do
            :go -> send(parent, {:done, self(), fun.(i)})
          end
        end)
      end

    Enum.each(pids, &send(&1, :go))

    for pid <- pids do
      receive do
        {:done, ^pid, result} -> result
      after
        30_000 -> flunk("a creator did not finish")
      end
    end
  end

  describe "FileBacked: a key is created once and never replaced" do
    test "a store that was never put into an outage creates and opens keys", %{parent: parent} do
      _ = new_store(parent)
      :persistent_term.erase({FileBacked, :outage})
      s = subj()

      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, dek} = FileBacked.unwrap(s)
      assert byte_size(dek) == 32
    end

    test "a second generate returns the stored key, and a different subject gets a different key", %{parent: parent} do
      dir = new_store(parent)
      a = subj()
      b = subj()

      assert {:ok, first} = FileBacked.generate_subject_key(a)
      assert {:ok, ^first} = FileBacked.generate_subject_key(a)
      assert File.read!(dek(dir, a)) == first

      assert {:ok, dek_before} = FileBacked.unwrap(a)
      assert {:ok, _} = FileBacked.generate_subject_key(a)
      assert {:ok, ^dek_before} = FileBacked.unwrap(a)

      # control: another subject has its own key
      assert {:ok, other} = FileBacked.generate_subject_key(b)
      refute other == first
    end

    test "16 concurrent first calls for the blind-index subject all end with the same key" do
      for round <- 1..@rounds do
        parent = Path.join(@base, "conc#{round}_#{System.unique_integer([:positive])}")
        File.mkdir_p!(parent)
        dir = new_store(parent)

        try do
          results = at_once(@creators, fn _ -> FileBacked.generate_subject_key("sys:bidx") end)

          assert [{:ok, stored}] = results |> Enum.uniq()
          assert File.read!(dek(dir, "sys:bidx")) == stored
          assert leftovers(dir, "sys:bidx") == ["sys:bidx.dek"]
        after
          File.rm_rf!(parent)
        end
      end
    end

    test "concurrent first calls for distinct subjects each get their own key", %{parent: parent} do
      dir = new_store(parent)
      ids = for i <- 1..@creators, do: "ctl-#{i}-#{System.unique_integer([:positive])}"

      results = at_once(@creators, fn i -> FileBacked.generate_subject_key(Enum.at(ids, i - 1)) end)

      keys = for {:ok, k} <- results, do: k
      assert length(Enum.uniq(keys)) == @creators

      for {id, key} <- Enum.zip(ids, keys), do: assert(File.read!(dek(dir, id)) == key)
    end
  end

  describe "FileBacked: whole files, owner-only from the first moment" do
    test "the temporary file, the key, the tombstone and both directories are owner-only", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      me = self()

      assert_raise RuntimeError, "stop", fn ->
        FileBacked.generate_subject_key(s,
          # the file is made permissive right after it is created, whatever the process umask is: the store
          # must close it to the owner before the seam below and before any byte is written
          after_create: fn tmp -> File.chmod!(tmp, 0o644) end,
          after_open: fn tmp ->
            send(me, {:tmp_empty, mode(tmp), File.stat!(tmp).size})
            raise "stop"
          end
        )
      end

      assert_received {:tmp_empty, 0o600, 0}

      assert_raise RuntimeError, "stop", fn ->
        FileBacked.generate_subject_key(s,
          after_write: fn tmp ->
            send(me, {:tmp_key, mode(tmp), File.stat!(tmp).size, Path.basename(tmp)})
            raise "stop"
          end
        )
      end

      assert_received {:tmp_key, 0o600, 60, tmp_name}
      refute String.ends_with?(tmp_name, ".dek")

      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert mode(dek(dir, s)) == 0o600

      assert_raise RuntimeError, "stop", fn ->
        FileBacked.shred(s,
          after_write: fn tmp ->
            send(me, {:tmp_tomb, mode(tmp), File.stat!(tmp).size > 0})
            raise "stop"
          end
        )
      end

      assert_received {:tmp_tomb, 0o600, true}
      assert File.exists?(dek(dir, s))
      refute File.exists?(tomb(dir, s))

      assert {:ok, %{state: :shredded}} = FileBacked.shred(s)
      assert mode(tomb(dir, s)) == 0o600

      assert mode(dir) == 0o700
      assert mode(subjects(dir)) == 0o700
    end

    test "a development store created under a permissive umask is still owner-only", %{parent: parent} do
      dir = Path.join(parent, "open#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "subjects"))
      File.chmod!(dir, 0o755)
      File.chmod!(subjects(dir), 0o755)
      Application.put_env(:samen_core, :kms_key_dir, dir)

      :ok = FileBacked.init!()

      assert mode(dir) == 0o700
      assert mode(subjects(dir)) == 0o700
    end

    test "a write that stops before the key is linked leaves no key, no temporary file, and a retry succeeds",
         %{parent: parent} do
      dir = new_store(parent)
      s = subj()

      assert_raise RuntimeError, "stop", fn ->
        FileBacked.generate_subject_key(s, after_write: fn _tmp -> raise "stop" end)
      end

      refute File.exists?(dek(dir, s))
      assert leftovers(dir, s) == []
      assert FileBacked.key_material_present?(s) == false
      assert {:ok, %{state: :absent}} = FileBacked.attest(s)

      assert {:ok, wrapped} = FileBacked.generate_subject_key(s)
      assert File.read!(dek(dir, s)) == wrapped
      assert {:ok, %{state: :active}} = FileBacked.attest(s)
    end
  end

  describe "FileBacked: a temporary file left by a stopped writer" do
    test "is never read as a key, never blocks a create, and the key-directory check passes", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key("other-" <> s)
      leftover = Path.join(subjects(dir), s <> ".dek.0000000000000000.tmp")
      File.write!(leftover, "partial")
      File.chmod!(leftover, 0o600)

      assert FileBacked.key_material_present?(s) == false
      assert {:ok, %{state: :absent}} = FileBacked.attest(s)
      assert {:error, :absent} = FileBacked.unwrap(s)
      assert {:ok, active} = FileBacked.list_active_subjects()
      assert active == ["other-" <> s]

      assert {:ok, wrapped} = FileBacked.generate_subject_key(s)
      assert File.read!(dek(dir, s)) == wrapped
      assert {:ok, _} = FileBacked.unwrap(s)
      # the leftover is not a key and is not opened as one
      assert File.read!(leftover) == "partial"

      # control: the key-directory check treats the directory the same with the leftover present
      opts = [temp_roots: [], mountinfo: no_mountinfo(parent), trusted_root: parent]
      assert {:ok, _} = KeyDir.check(dir, opts)
      File.rm!(leftover)
      assert {:ok, _} = KeyDir.check(dir, opts)
    end

    test "initialising a store removes old leftovers once; a recent one is kept; a later create sweeps nothing",
         %{parent: parent} do
      dir = Path.join(parent, "init#{System.unique_integer([:positive])}")
      File.mkdir_p!(subjects(dir))
      Application.put_env(:samen_core, :kms_key_dir, dir)
      old = Path.join(subjects(dir), "x.dek.1111111111111111.tmp")
      old_master = Path.join(dir, "master.key.3333333333333333.tmp")
      recent = Path.join(subjects(dir), "y.tombstone.2222222222222222.tmp")
      for f <- [old, old_master, recent], do: File.write!(f, "a")
      File.touch!(old, {{2020, 1, 1}, {0, 0, 0}})
      File.touch!(old_master, {{2020, 1, 1}, {0, 0, 0}})

      :ok = FileBacked.init!()

      refute File.exists?(old)
      refute File.exists?(old_master)
      assert File.exists?(recent)

      # a leftover that turns old after initialisation is not looked for by the writes that follow
      later = Path.join(subjects(dir), "z.dek.4444444444444444.tmp")
      File.write!(later, "a")
      File.touch!(later, {{2020, 1, 1}, {0, 0, 0}})
      assert {:ok, _} = FileBacked.generate_subject_key(subj())
      assert File.exists?(later)
    end

    test "a leftover is old once it is more than ten minutes behind the clock", %{parent: parent} do
      dir = new_store(parent)
      edge = Path.join(subjects(dir), "e.dek.5555555555555555.tmp")
      past = Path.join(subjects(dir), "p.dek.6666666666666666.tmp")
      File.write!(edge, "a")
      File.write!(past, "b")
      %{mtime: t} = File.stat!(edge, time: :posix)
      File.touch!(edge, t)
      File.touch!(past, t)

      assert :ok = FileBacked.sweep_stale_temps(now: t + 600)
      assert File.exists?(edge)
      assert File.exists?(past)

      assert :ok = FileBacked.sweep_stale_temps(now: t + 601)
      refute File.exists?(edge)
      refute File.exists?(past)
    end

    test "the key material of an erased subject includes no leftover of its own", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      other = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      mine = Path.join(subjects(dir), s <> ".dek.3333333333333333.tmp")
      theirs = Path.join(subjects(dir), other <> ".dek.4444444444444444.tmp")
      File.write!(mine, "wrapped?")
      File.write!(theirs, "wrapped?")

      assert {:ok, %{state: :shredded}} = FileBacked.shred(s)

      refute File.exists?(mine)
      assert File.exists?(theirs)
    end

    test "shred removes exactly the key and tombstone leftovers of its own subject", %{parent: parent} do
      dir = new_store(parent)
      assert {:ok, _} = FileBacked.generate_subject_key("a")
      own_dek = Path.join(subjects(dir), "a.dek.0123456789abcdef.tmp")
      own_tomb = Path.join(subjects(dir), "a.tombstone.0123456789abcdef.tmp")
      # the leftover of the subject named "a.dek.x" starts with the same letters
      near = Path.join(subjects(dir), "a.dek.x.dek.0123456789abcdef.tmp")
      short_tail = Path.join(subjects(dir), "a.dek.abc.tmp")
      plain = Path.join(subjects(dir), "a.dek.0123456789abcdef.tmp.keep")
      for f <- [own_dek, own_tomb, near, short_tail, plain], do: File.write!(f, "wrapped?")

      assert {:ok, %{state: :shredded}} = FileBacked.shred("a")

      refute File.exists?(own_dek)
      refute File.exists?(own_tomb)
      assert File.exists?(near)
      assert File.exists?(short_tail)
      assert File.exists?(plain)
    end
  end

  describe "FileBacked: a suspended creator or shred cannot undo an erasure" do
    test "a creator suspended before its link ends refused, and no key is left", %{parent: parent} do
      dir = new_store(parent)
      s = subj()

      result =
        FileBacked.generate_subject_key(s,
          after_write: fn _tmp ->
            # while this creator waits, another creator keys the subject and the subject is erased
            assert {:ok, _} = FileBacked.generate_subject_key(s)
            assert {:ok, %{state: :shredded}} = FileBacked.shred(s)
          end
        )

      assert {:error, :shredded} = result
      refute File.exists?(dek(dir, s))
      assert leftovers(dir, s) == [s <> ".tombstone"]
      assert FileBacked.key_material_present?(s) == false
      assert {:error, :shredded} = FileBacked.unwrap(s)

      # control: a creator that is not overtaken by an erasure keeps its key
      other = subj()
      assert {:ok, wrapped} = FileBacked.generate_subject_key(other, after_write: fn _tmp -> :ok end)
      assert File.read!(dek(dir, other)) == wrapped
    end

    test "a creator that passed its tombstone check before an erasure removes the key it then links", %{parent: parent} do
      dir = new_store(parent)
      s = subj()

      result =
        FileBacked.generate_subject_key(s,
          before_create: fn _path ->
            # the creator has found no tombstone and is about to write; meanwhile the subject is keyed and erased
            assert {:ok, _} = FileBacked.generate_subject_key(s)
            assert {:ok, %{state: :shredded}} = FileBacked.shred(s)
          end
        )

      assert {:error, :shredded} = result
      refute File.exists?(dek(dir, s))
      assert leftovers(dir, s) == [s <> ".tombstone"]
      assert FileBacked.key_material_present?(s) == false
      assert {:ok, %{state: :shredded}} = FileBacked.attest(s)
    end

    test "a shred that finds the key already gone reports the erasure another shred recorded", %{parent: parent} do
      _ = new_store(parent)
      s = subj()
      me = self()
      {:ok, _} = FileBacked.generate_subject_key(s)

      result =
        FileBacked.shred(s,
          after_tombstone_check: fn ->
            assert {:ok, %{attestation_id: aid}} = FileBacked.shred(s)
            send(me, {:winner, aid})
          end
        )

      assert_received {:winner, aid}
      assert {:ok, %{state: :shredded, attestation_id: ^aid}} = result

      # control: a subject that never had a key is still reported absent
      assert {:error, :absent} = FileBacked.shred(subj(), after_tombstone_check: fn -> :ok end)
    end

    test "two shreds that both write the tombstone end with one recorded attestation", %{parent: parent} do
      _ = new_store(parent)
      s = subj()
      me = self()
      {:ok, _} = FileBacked.generate_subject_key(s)

      result =
        FileBacked.shred(s,
          after_write: fn _tmp ->
            # the second shred records its tombstone while the first waits to link its own
            assert {:ok, %{attestation_id: aid}} = FileBacked.shred(s)
            send(me, {:winner, aid})
          end
        )

      assert_received {:winner, aid}
      assert {:ok, %{state: :shredded, attestation_id: ^aid}} = result
      assert {:ok, %{attestation_id: ^aid}} = FileBacked.attest(s)
    end
  end

  describe "FileBacked: a shred whose tombstone name is taken" do
    test "returns the attestation already recorded and finishes the removal", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)

      result =
        FileBacked.shred(s,
          after_write: fn _tmp ->
            # another shred records its tombstone, and stops before it removes the key
            assert_raise RuntimeError, "stop", fn ->
              FileBacked.shred(s, after_tombstone: fn -> raise "stop" end)
            end
          end
        )

      assert {:ok, %{attestation_id: aid}} = FileBacked.attest(s)
      assert {:ok, %{state: :shredded, attestation_id: ^aid}} = result
      refute File.exists?(dek(dir, s))
      assert FileBacked.key_material_present?(s) == false
    end
  end

  describe "FileBacked: an interrupted erasure is finished" do
    # The state a creator's death leaves: the subject was erased while the creator waited, then the creator linked its
    # key and stopped before it looked for a tombstone again.
    defp stop_creator_after_link(s) do
      killed = fn from, to ->
        :ok = :file.make_link(from, to)
        raise "stopped"
      end

      assert_raise RuntimeError, "stopped", fn ->
        FileBacked.generate_subject_key(s,
          before_create: fn _path ->
            assert {:ok, _} = FileBacked.generate_subject_key(s)
            assert {:ok, %{state: :shredded}} = FileBacked.shred(s)
          end,
          link: killed
        )
      end
    end

    test "a key linked beside a tombstone is removed when the store starts", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      other = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(other)
      stop_creator_after_link(s)

      assert File.exists?(dek(dir, s)) and File.exists?(tomb(dir, s))
      assert FileBacked.key_material_present?(s) == true

      # the next start of the store
      assert :ok = FileBacked.finish_interrupted_erasures()

      refute File.exists?(dek(dir, s))
      assert leftovers(dir, s) == [s <> ".tombstone"]
      assert FileBacked.key_material_present?(s) == false
      assert {:error, :shredded} = FileBacked.unwrap(s)
      # control: a subject without a tombstone keeps its key
      assert {:ok, _} = FileBacked.unwrap(other)
    end

    test "initialising a store finishes the erasures a stopped shred left", %{parent: parent} do
      dir = Path.join(parent, "restart#{System.unique_integer([:positive])}")
      Application.put_env(:samen_core, :kms_key_dir, dir)
      :ok = FileBacked.init!()
      s = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)

      assert_raise RuntimeError, "stop", fn ->
        FileBacked.shred(s, after_tombstone: fn -> raise "stop" end)
      end

      assert File.exists?(dek(dir, s))
      # a new runtime has not initialised this directory yet
      :persistent_term.erase({FileBacked, :swept, dir})
      :ok = FileBacked.init!()

      refute File.exists?(dek(dir, s))
      assert FileBacked.key_material_present?(s) == false
    end

    test "a key removal is followed by a directory sync, and a failed sync is not a destroyed key", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      me = self()
      {:ok, _} = FileBacked.generate_subject_key(s)

      sync = fn path ->
        send(me, {:synced, path, File.exists?(dek(dir, s))})
        {:error, :eio}
      end

      assert {:error, :key_material_not_destroyed} = FileBacked.shred(s, sync: sync)
      assert_received {:synced, synced, false}
      assert synced == subjects(dir)
      # the tombstone is the record of erasure, and the next shred finishes the job
      assert {:ok, %{state: :shredded, attestation_id: aid}} = FileBacked.attest(s)
      assert {:ok, %{attestation_id: ^aid}} = FileBacked.shred(s)

      # control: a sync that succeeds is a destroyed key
      other = subj()
      {:ok, _} = FileBacked.generate_subject_key(other)
      assert {:ok, %{state: :shredded}} = FileBacked.shred(other, sync: fn _ -> :ok end)
    end
  end

  describe "FileBacked: an unreadable or foreign key file is an unavailable store" do
    test "a key file that vanished while it was read reports the erasure, or an unavailable store", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      other = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)
      {:ok, _} = FileBacked.generate_subject_key(other)

      # a shred completes between the look and the read
      assert {:error, :shredded} =
               FileBacked.generate_subject_key(s, before_read: fn -> assert {:ok, _} = FileBacked.shred(s) end)

      # the key disappears with no tombstone: unavailable, and on the record
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :unavailable} =
                   FileBacked.generate_subject_key(other, before_read: fn -> File.rm!(dek(dir, other)) end)
        end)

      assert log =~ subjects(dir)
      refute log =~ other
    end

    test "a dangling symbolic link at the key name is refused, not followed and not retried", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      File.ln_s!(Path.join(dir, "nowhere"), dek(dir, s))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :unavailable} = FileBacked.generate_subject_key(s)
        end)

      assert log =~ subjects(dir)
      assert log =~ "not_a_regular_file"
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dek(dir, s))
      refute File.exists?(Path.join(dir, "nowhere"))
      assert leftovers(dir, s) == [s <> ".dek"]

      # a directory at the key name is refused the same way
      d = subj()
      File.mkdir!(dek(dir, d))
      ExUnit.CaptureLog.capture_log(fn -> assert {:error, :unavailable} = FileBacked.generate_subject_key(d) end)
    end

    test "a key file that appears under a link at the moment of the link is not followed", %{parent: parent} do
      dir = new_store(parent)
      s = subj()

      # another writer's name is taken by a link while this creator waits to write
      result =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :unavailable} =
                   FileBacked.generate_subject_key(s, before_create: fn _ -> File.ln_s!(Path.join(dir, "nowhere"), dek(dir, s)) end)
        end)

      assert result =~ subjects(dir)
    end
  end

  describe "FileBacked: the sweep removes only the store's own temporary files" do
    test "an operator's file named like a temporary file is kept, in both directories", %{parent: parent} do
      dir = Path.join(parent, "own#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "subjects"))
      Application.put_env(:samen_core, :kms_key_dir, dir)
      old = {{2020, 1, 1}, {0, 0, 0}}

      ours = [
        Path.join(dir, "master.key.0123456789abcdef.tmp"),
        Path.join(dir, ".probe.0123456789abcdef.tmp"),
        Path.join(subjects(dir), "a.dek.0123456789abcdef.tmp"),
        Path.join(subjects(dir), "a.tombstone.0123456789abcdef.tmp"),
        Path.join(subjects(dir), ".probe.0123456789abcdef.tmp")
      ]

      foreign = [
        Path.join(dir, "notes.tmp"),
        Path.join(dir, "a.dek.0123456789abcdef.tmp"),
        Path.join(subjects(dir), "notes.tmp"),
        Path.join(subjects(dir), "master.key.0123456789abcdef.tmp"),
        Path.join(subjects(dir), "a.dek.tmp"),
        Path.join(subjects(dir), "a.dek.0123456789abcde.tmp")
      ]

      for f <- ours ++ foreign do
        File.write!(f, "x")
        File.touch!(f, old)
      end

      :ok = FileBacked.init!()

      for f <- ours, do: refute(File.exists?(f), f)
      for f <- foreign, do: assert(File.exists?(f), f)
    end
  end

  describe "FileBacked: a failed write is an unavailable store, not a crash" do
    test "a key that cannot be linked leaves nothing behind and reports the store path without the subject",
         %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      fail = fn _from, _to -> {:error, :enospc} end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :unavailable} = FileBacked.generate_subject_key(s, link: fail)
        end)

      refute File.exists?(dek(dir, s))
      assert leftovers(dir, s) == []
      assert log =~ subjects(dir)
      assert log =~ "enospc"
      refute log =~ s

      # control: the same call without the failure creates the key
      assert {:ok, _} = FileBacked.generate_subject_key(s)
    end

    test "a tombstone that cannot be linked leaves the key and reports unavailable", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.shred(s, link: fn _from, _to -> {:error, :eio} end)
      end)

      assert File.exists?(dek(dir, s))
      refute File.exists?(tomb(dir, s))
      assert leftovers(dir, s) == [s <> ".dek"]
      assert {:ok, %{state: :active}} = FileBacked.attest(s)
    end

    test "a temporary file that cannot be opened exclusively is a failed write", %{parent: parent} do
      dir = new_store(parent)
      s = subj()

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.generate_subject_key(s, open: fn _path, _modes -> {:error, :eacces} end)
      end)

      refute File.exists?(dek(dir, s))
    end

    test "the temporary file is opened exclusively", %{parent: parent} do
      _ = new_store(parent)
      me = self()

      assert {:ok, _} =
               FileBacked.generate_subject_key(subj(),
                 open: fn path, modes ->
                   send(me, {:modes, modes})
                   :file.open(path, modes)
                 end
               )

      assert_received {:modes, modes}
      assert :exclusive in modes
    end
  end

  describe "FileBacked: the development master key appears whole or not at all" do
    test "the master key is linked complete from a temporary file", %{parent: parent} do
      dir = Path.join(parent, "m#{System.unique_integer([:positive])}")
      Application.put_env(:samen_core, :kms_key_dir, dir)
      master = Path.join(dir, "master.key")
      me = self()

      :ok =
        FileBacked.init!(&Mix.env/0,
          after_write: fn tmp ->
            send(me, {:before_link, File.exists?(master), File.stat!(tmp).size, mode(tmp)})
          end
        )

      assert_received {:before_link, false, 32, 0o600}
      assert byte_size(File.read!(master)) == 32
      assert mode(master) == 0o600

      # an existing master key is never replaced
      before = File.read!(master)
      :ok = FileBacked.init!()
      assert File.read!(master) == before
    end

    test "concurrent first uses of a new store never read an empty or short master key" do
      for round <- 1..@rounds do
        parent = Path.join(@base, "mast#{round}_#{System.unique_integer([:positive])}")
        dir = Path.join(parent, "keys")
        File.mkdir_p!(parent)
        Application.put_env(:samen_core, :kms_key_dir, dir)

        try do
          sizes =
            at_once(@creators, fn _ ->
              :ok = FileBacked.init!()
              byte_size(File.read!(Path.join(dir, "master.key")))
            end)

          assert Enum.uniq(sizes) == [32]
        after
          File.rm_rf!(parent)
        end
      end
    end
  end

  describe "FileBacked: an erased subject never gets a new key" do
    test "generate after shred is refused and the key stays absent", %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      keeper = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, _} = FileBacked.generate_subject_key(keeper)
      assert {:ok, %{attestation_id: aid}} = FileBacked.shred(s)

      me = self()
      refused = FileBacked.generate_subject_key(s, open: fn _path, _modes -> send(me, :opened) end)
      assert {:error, :shredded} = refused
      # the refusal comes before any file is written
      refute_received :opened

      refute File.exists?(dek(dir, s))
      assert leftovers(dir, s) == [s <> ".tombstone"]
      assert FileBacked.key_material_present?(s) == false
      assert {:error, :shredded} = FileBacked.unwrap(s)
      assert {:ok, %{state: :shredded, attestation_id: ^aid}} = FileBacked.attest(s)
      assert {:ok, active} = FileBacked.list_active_subjects()
      refute s in active

      # control: another subject's key is untouched
      assert {:ok, _} = FileBacked.unwrap(keeper)
    end

    test "shredding twice returns the same attestation", %{parent: parent} do
      _ = new_store(parent)
      s = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, %{attestation_id: aid}} = FileBacked.shred(s)
      assert {:ok, %{attestation_id: ^aid, state: :shredded}} = FileBacked.shred(s)
      assert {:error, :absent} = FileBacked.shred(subj())
    end

    test "a shred that stops after the tombstone is finished by the next shred, with the same attestation",
         %{parent: parent} do
      dir = new_store(parent)
      s = subj()
      {:ok, _} = FileBacked.generate_subject_key(s)

      assert_raise RuntimeError, "stop", fn ->
        FileBacked.shred(s, after_tombstone: fn -> raise "stop" end)
      end

      # tombstone first: it is there, and the key has not been removed yet
      assert File.exists?(tomb(dir, s))
      assert File.exists?(dek(dir, s))
      assert {:ok, %{state: :shredded, attestation_id: aid}} = FileBacked.attest(s)
      assert {:error, :shredded} = FileBacked.unwrap(s)
      assert FileBacked.key_material_present?(s) == true
      assert {:ok, active} = FileBacked.list_active_subjects()
      refute s in active

      assert {:ok, %{state: :shredded, attestation_id: ^aid}} = FileBacked.shred(s)

      refute File.exists?(dek(dir, s))
      assert FileBacked.key_material_present?(s) == false
      assert {:error, :shredded} = FileBacked.generate_subject_key(s)
    end
  end

  describe "InMemory follows the same two rules" do
    test "a repeated generate returns the stored key while another subject gets another key" do
      a = subj()
      b = subj()
      assert {:ok, first} = InMemory.generate_subject_key(a)
      assert {:ok, ^first} = InMemory.generate_subject_key(a)
      assert {:ok, dek} = InMemory.unwrap(a)
      assert {:ok, ^dek} = InMemory.unwrap(a)
      assert {:ok, other} = InMemory.generate_subject_key(b)
      refute other == first
    end

    test "concurrent first calls for one subject end with one key" do
      s = subj()
      results = at_once(@creators, fn _ -> InMemory.generate_subject_key(s) end)
      assert [{:ok, _}] = Enum.uniq(results)
    end

    test "an erased subject's key is not created again" do
      s = subj()
      keeper = subj()
      {:ok, _} = InMemory.generate_subject_key(s)
      {:ok, _} = InMemory.generate_subject_key(keeper)
      assert {:ok, %{attestation_id: aid}} = InMemory.shred(s)

      assert {:error, :shredded} = InMemory.generate_subject_key(s)

      assert InMemory.key_material_present?(s) == false
      assert {:error, :shredded} = InMemory.unwrap(s)
      assert {:ok, %{state: :shredded, attestation_id: ^aid}} = InMemory.attest(s)
      assert {:ok, _} = InMemory.unwrap(keeper)
    end
  end

  defp no_mountinfo(parent) do
    path = Path.join(parent, "mountinfo_ext4")
    File.write!(path, "36 35 98:0 / / rw,noatime - ext4 src rw\n")
    path
  end
end
