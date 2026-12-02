defmodule Samen.KmsKeyDirTest do
  @moduledoc """
  A production build keeps its master key in a directory you configure. `Samen.Kms.KeyDir.check/2` states the
  rules that directory satisfies; `create_master_key/2` creates the key once, exclusively.

  Every rule has one test that proves the refusal and, in the same test, the positive control: the same directory
  without the one fault is accepted. Fixture directories live under the build path (never the system temp
  directory), which the rules treat as durable storage.
  """
  use ExUnit.Case, async: false

  import Bitwise

  alias Samen.Kms.Crypto
  alias Samen.Kms.KeyDir

  @base Path.join(Mix.Project.build_path(), "kms_key_dir_test")

  setup do
    parent = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o755)

    saved = for k <- ["TMPDIR", "TEMP", "TMP", "PATH"], do: {k, System.get_env(k)}

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))

      chmod_tree(parent)
      File.rm_rf!(parent)
    end)

    {:ok, parent: parent}
  end

  defp chmod_tree(path) do
    File.chmod(path, 0o700)

    case File.ls(path) do
      {:ok, entries} ->
        for e <- entries do
          full = Path.join(path, e)
          if File.lstat!(full).type == :directory, do: chmod_tree(full)
        end

      _ ->
        :ok
    end
  end

  # A prepared key directory: mode 0700, `subjects/` mode 0700, optionally a 32-byte `master.key` mode 0600.
  defp prepared(parent, opts \\ []) do
    dir = Path.join(parent, "keys#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "subjects"))
    File.chmod!(dir, 0o700)
    File.chmod!(Path.join(dir, "subjects"), 0o700)

    if Keyword.get(opts, :master, true) do
      path = Path.join(dir, "master.key")
      File.write!(path, :crypto.strong_rand_bytes(32))
      File.chmod!(path, 0o600)
    end

    dir
  end

  defp master_path(dir), do: Path.join(dir, "master.key")
  defp subjects(dir), do: Path.join(dir, "subjects")

  defp put_dek(dir, name, master) do
    File.write!(Path.join(subjects(dir), name <> ".dek"), Crypto.wrap(master, Crypto.generate_dek()))
  end

  defp assert_rule(result, rule) do
    assert {:error, ^rule, message} = result
    assert is_binary(message) and message != ""
    message
  end

  defp mode(path), do: File.stat!(path).mode &&& 0o7777

  defp mountinfo(parent, lines) do
    path = Path.join(parent, "mountinfo#{System.unique_integer([:positive])}")
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  defp mount_line(mount_point, fstype), do: "36 35 98:0 / #{mount_point} rw,noatime - #{fstype} src rw"

  describe "check/2 on a prepared directory" do
    test "a prepared directory with a 32-byte master key is accepted", %{parent: p} do
      assert :ok = KeyDir.check(prepared(p))
    end

    test "a prepared directory whose wrapped keys open under its master key is accepted", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      put_dek(dir, "sys:bidx", master)
      put_dek(dir, "other", master)
      assert :ok = KeyDir.check(dir)
    end
  end

  describe "not configured / relative" do
    test "an unset or empty directory is refused", %{parent: p} do
      assert :ok = KeyDir.check(prepared(p))
      assert_rule(KeyDir.check(nil), :not_configured)
      assert_rule(KeyDir.check(""), :not_configured)
    end

    test "a relative directory is refused", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)
      assert_rule(KeyDir.check("keys/relative"), :relative)
      assert_rule(KeyDir.check("./keys"), :relative)
    end
  end

  describe "temporary storage" do
    test "directories under the temporary roots are refused, including paths that do not exist yet", %{parent: p} do
      assert :ok = KeyDir.check(prepared(p))
      unique = "samen_kd_absent_#{System.unique_integer([:positive])}"

      for root <- [System.tmp_dir!(), "/tmp", "/var/tmp", "/dev/shm"] do
        assert_rule(KeyDir.check(Path.join(root, unique)), :temporary)
      end

      assert_rule(KeyDir.check("/tmp"), :temporary)
      assert_rule(KeyDir.check("/var/tmp/"), :temporary)
    end

    test "a path that only shares a prefix with a temporary root is not temporary", %{parent: p} do
      dir = prepared(p)
      System.put_env("TMPDIR", dir <> "x")
      assert :ok = KeyDir.check(dir)
    end

    test "TMPDIR, TEMP and TMP each name a temporary root, whether or not the directory exists", %{parent: p} do
      good = prepared(p)
      decoy = prepared(p, master: false)
      assert :ok = KeyDir.check(good)

      for var <- ["TMPDIR", "TEMP", "TMP"] do
        for other <- ["TMPDIR", "TEMP", "TMP"], do: System.put_env(other, decoy)
        ghost = Path.join(p, "ghost_#{var}")
        System.put_env(var, ghost)
        assert_rule(KeyDir.check(Path.join(ghost, "keys")), :temporary)
        assert :ok = KeyDir.check(good)
        System.put_env(var, p)
        assert_rule(KeyDir.check(good), :temporary)
      end
    end

    test "a TMPDIR of / does not make every directory temporary", %{parent: p} do
      good = prepared(p)
      System.put_env("TMPDIR", "/")
      assert :ok = KeyDir.check(good)
    end

    test "a symlink into the temporary directory is refused, a symlink elsewhere is followed", %{parent: p} do
      good = prepared(p)
      link = Path.join(p, "to_tmp")
      :ok = File.ln_s(System.tmp_dir!(), link)
      assert_rule(KeyDir.check(Path.join(link, "keys")), :temporary)
      assert_rule(KeyDir.check(link), :temporary)

      ok_link = Path.join(p, "to_good")
      :ok = File.ln_s(good, ok_link)
      assert :ok = KeyDir.check(ok_link)
    end

    test "a chain of symlinks with .. components resolves to the real location", %{parent: p} do
      good = prepared(p)
      hop = Path.join(p, "hop")
      :ok = File.ln_s(Path.join(System.tmp_dir!(), "x"), hop)
      assert_rule(KeyDir.check(Path.join([hop, "..", "y"])), :temporary)

      rel = Path.join(p, "rel")
      :ok = File.ln_s(Path.basename(good), rel)
      assert :ok = KeyDir.check(rel)
      assert :ok = KeyDir.check(Path.join([p, "nothing", "..", Path.basename(good)]))
    end
  end

  describe "realpath/1" do
    test "resolves relative and absolute links, dot components and missing tails", %{parent: p} do
      real = prepared(p)
      {:ok, base} = KeyDir.realpath(real)
      a = Path.join(p, "a")
      b = Path.join(p, "b")
      :ok = File.ln_s(base, a)
      :ok = File.ln_s("a", b)
      assert {:ok, ^base} = KeyDir.realpath(b)
      assert {:ok, ^base} = KeyDir.realpath(Path.join(b, "."))
      assert {:ok, tail} = KeyDir.realpath(Path.join([b, "missing", "deeper"]))
      assert tail == Path.join([base, "missing", "deeper"])
      assert {:ok, ^base} = KeyDir.realpath(Path.join([b, "subjects", ".."]))
    end

    test "a link loop and a chain longer than 40 hops are refused", %{parent: p} do
      loop = Path.join(p, "loop")
      :ok = File.ln_s(loop, loop)
      assert {:error, :eloop} = KeyDir.realpath(loop)

      real = prepared(p)
      links = for i <- 0..40, do: Path.join(p, "h#{i}")
      links |> Enum.zip(tl(links) ++ [real]) |> Enum.each(fn {l, t} -> :ok = File.ln_s(t, l) end)
      assert {:error, :eloop} = KeyDir.realpath(hd(links))
      assert {:ok, _} = KeyDir.realpath(Enum.at(links, 2))

      assert_rule(KeyDir.check(loop), :not_directory)
    end
  end

  describe "ancestors" do
    test "a world-writable ancestor is refused; the same directory under a 0755 ancestor is accepted", %{parent: p} do
      holder = Path.join(p, "holder")
      File.mkdir_p!(holder)
      good = prepared(holder)
      File.chmod!(holder, 0o755)
      assert :ok = KeyDir.check(good)

      for m <- [0o777, 0o757, 0o703, 0o1777] do
        File.chmod!(holder, m)
        assert_rule(KeyDir.check(good), :world_writable_parent)
      end

      File.chmod!(holder, 0o775)
      assert :ok = KeyDir.check(good)
    end

    test "the key directory itself is judged by its own mode, not as an ancestor", %{parent: p} do
      dir = prepared(p)
      File.chmod!(dir, 0o703)
      assert_rule(KeyDir.check(dir), :too_open)
    end
  end

  describe "the directory itself" do
    test "a path that is not a directory is refused", %{parent: p} do
      good = prepared(p)
      assert :ok = KeyDir.check(good)
      file = Path.join(p, "afile")
      File.write!(file, "x")
      File.chmod!(file, 0o700)
      assert_rule(KeyDir.check(file), :not_directory)
      assert_rule(KeyDir.check(Path.join(p, "does_not_exist")), :not_directory)
    end

    test "a directory owned by another user is refused; the same directory under its owner is accepted", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      assert :ok = KeyDir.check(dir, uid: owner)
      assert_rule(KeyDir.check(dir, uid: owner + 1), :wrong_owner)
    end

    test "an unknown process user is refused", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)
      assert_rule(KeyDir.check(dir, uid: :unknown), :owner_unknown)
    end

    test "the process user comes from the process table, else from id -u, else is unknown", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      assert :ok = KeyDir.check(dir, proc_self: p)
      assert :ok = KeyDir.check(dir, proc_self: Path.join(p, "no_such_proc"))
      assert KeyDir.process_uid(p) == {:ok, owner}
      assert KeyDir.process_uid(Path.join(p, "no_such_proc")) == {:ok, owner}

      System.put_env("PATH", "")
      assert KeyDir.process_uid(Path.join(p, "no_such_proc")) == :unknown
      assert_rule(KeyDir.check(dir, proc_self: Path.join(p, "no_such_proc")), :owner_unknown)
    end

    test "a directory open to group or others is refused", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)

      for m <- [0o770, 0o750, 0o710, 0o740, 0o707, 0o705, 0o701, 0o704] do
        File.chmod!(dir, m)
        assert_rule(KeyDir.check(dir), :too_open)
      end

      File.chmod!(dir, 0o500)
      assert :ok = KeyDir.check(dir)
    end
  end

  describe "ephemeral mounts" do
    test "tmpfs, ramfs, overlay and aufs mounts are refused; ext4 and xfs are accepted", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)

      for fs <- ["tmpfs", "ramfs", "overlay", "aufs"] do
        info = mountinfo(p, [mount_line("/", "ext4"), mount_line(real, fs)])
        assert_rule(KeyDir.check(dir, mountinfo: info), :ephemeral_mount)
      end

      for fs <- ["ext4", "xfs", "nfs4"] do
        info = mountinfo(p, [mount_line("/", "tmpfs"), mount_line(real, fs)])
        assert :ok = KeyDir.check(dir, mountinfo: info)
      end
    end

    test "the longest mount point decides; the last listing of one mount point decides", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      parent = Path.dirname(real)

      assert :ok =
               KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(real, "ext4"), mount_line(parent, "tmpfs")]))

      assert :ok = KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line(parent, "tmpfs"), mount_line(real, "ext4")]))
      assert_rule(KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(parent, "tmpfs")])), :ephemeral_mount)
      assert_rule(KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line(real, "ext4"), mount_line(real, "tmpfs")])), :ephemeral_mount)
      assert :ok = KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line(real, "tmpfs"), mount_line(real, "ext4")]))
    end

    test "a mount at the root applies to every directory under it", %{parent: p} do
      dir = prepared(p)
      assert_rule(KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line("/", "overlay")])), :ephemeral_mount)
      assert :ok = KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4")]))
    end

    test "a mount point that only shares a name prefix does not apply; escaped spaces decode", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      assert :ok = KeyDir.check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(real <> "2", "tmpfs")]))

      spaced = Path.join(p, "with space")
      File.mkdir_p!(spaced)
      File.chmod!(spaced, 0o755)
      inner = prepared(spaced)
      {:ok, spaced_real} = KeyDir.realpath(spaced)
      escaped = String.replace(spaced_real, " ", "\\040")
      assert_rule(KeyDir.check(inner, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(escaped, "tmpfs")])), :ephemeral_mount)
    end

    test "an unreadable or malformed mount table is skipped", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir, mountinfo: Path.join(p, "absent"))
      assert :ok = KeyDir.check(dir, mountinfo: mountinfo(p, ["garbage", "1 2 3", "a b c d e f g - "]))
    end
  end

  describe "subjects/" do
    test "a missing or non-directory subjects/ is refused", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)
      File.rm_rf!(subjects(dir))
      assert_rule(KeyDir.check(dir), :subjects_missing)
      File.write!(subjects(dir), "x")
      assert_rule(KeyDir.check(dir), :subjects_missing)
    end

    test "a subjects/ open to group or others is refused", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)

      for m <- [0o770, 0o750, 0o710, 0o707, 0o705, 0o701, 0o704, 0o740] do
        File.chmod!(subjects(dir), m)
        assert_rule(KeyDir.check(dir), :subjects_too_open)
      end
    end
  end

  describe "master.key" do
    test "a missing master.key is refused; the message says to restore from backup when wrapped keys exist", %{parent: p} do
      empty = prepared(p, master: false)
      msg = assert_rule(KeyDir.check(empty), :master_missing)
      refute msg =~ "backup"

      held = prepared(p)
      master = File.read!(master_path(held))
      put_dek(held, "one", master)
      put_dek(held, "two", master)
      File.write!(Path.join(subjects(held), "gone.tombstone"), "{}")
      File.rm!(master_path(held))
      msg = assert_rule(KeyDir.check(held), :master_missing)
      assert msg =~ "restore master.key from"
      assert msg =~ "2 "
    end

    test "master.key must be a regular file", %{parent: p} do
      dir = prepared(p)
      real = File.read!(master_path(dir))
      File.rm!(master_path(dir))
      File.mkdir!(master_path(dir))
      assert_rule(KeyDir.check(dir), :master_not_regular)
      File.rm_rf!(master_path(dir))

      target = Path.join(dir, "elsewhere.key")
      File.write!(target, real)
      File.chmod!(target, 0o600)
      :ok = File.ln_s(target, master_path(dir))
      assert_rule(KeyDir.check(dir), :master_not_regular)
    end

    test "master.key owned by another user is refused", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      assert :ok = KeyDir.check(dir, uid: owner, master_uid: owner)
      assert_rule(KeyDir.check(dir, uid: owner, master_uid: owner + 1), :master_wrong_owner)
    end

    test "master.key open to group or others is refused", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)

      for m <- [0o640, 0o604, 0o660, 0o606, 0o644, 0o620, 0o602, 0o601, 0o610] do
        File.chmod!(master_path(dir), m)
        assert_rule(KeyDir.check(dir), :master_too_open)
      end

      File.chmod!(master_path(dir), 0o400)
      assert :ok = KeyDir.check(dir)
    end

    test "master.key must be exactly 32 bytes", %{parent: p} do
      dir = prepared(p)
      assert :ok = KeyDir.check(dir)

      for size <- [0, 1, 31, 33, 64] do
        File.write!(master_path(dir), :crypto.strong_rand_bytes(size))
        assert_rule(KeyDir.check(dir), :master_wrong_size)
      end
    end

    test "a wrapped key must open under master.key; sys:bidx is the one checked when present", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      stranger = :crypto.strong_rand_bytes(32)

      put_dek(dir, "sys:bidx", stranger)
      assert_rule(KeyDir.check(dir), :master_mismatch)

      put_dek(dir, "sys:bidx", master)
      assert :ok = KeyDir.check(dir)

      put_dek(dir, "zzz", stranger)
      assert :ok = KeyDir.check(dir)

      put_dek(dir, "sys:bidx", stranger)
      put_dek(dir, "zzz", master)
      assert_rule(KeyDir.check(dir), :master_mismatch)
    end

    test "without sys:bidx any wrapped key stands in; tombstones and other files are not wrapped keys", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      File.write!(Path.join(subjects(dir), "a.tombstone"), "{}")
      File.write!(Path.join(subjects(dir), "note.txt"), "x")
      assert :ok = KeyDir.check(dir)

      put_dek(dir, "alpha", master)
      assert :ok = KeyDir.check(dir)

      File.write!(Path.join(subjects(dir), "alpha.dek"), "not a wrapped key")
      assert_rule(KeyDir.check(dir), :master_mismatch)
    end
  end

  describe "create_master_key/2" do
    test "creates subjects/ and a 32-byte master.key (mode 0600) once; the result passes check/2", %{parent: p} do
      dir = Path.join(p, "fresh")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)

      assert :ok = KeyDir.create_master_key(dir)
      assert byte_size(File.read!(master_path(dir))) == 32
      assert mode(master_path(dir)) == 0o600
      assert mode(subjects(dir)) == 0o700
      assert :ok = KeyDir.check(dir)
    end

    test "a second call refuses and leaves the existing key bytes untouched", %{parent: p} do
      dir = prepared(p, master: false)
      assert :ok = KeyDir.create_master_key(dir)
      before = File.read!(master_path(dir))
      assert_rule(KeyDir.create_master_key(dir), :exists)
      assert File.read!(master_path(dir)) == before

      held = prepared(p)
      keep = File.read!(master_path(held))
      assert_rule(KeyDir.create_master_key(held), :exists)
      assert File.read!(master_path(held)) == keep
      put_dek(held, "one", keep)
      assert_rule(KeyDir.create_master_key(held), :exists)
      assert File.read!(master_path(held)) == keep
    end

    test "a directory that holds wrapped keys without a master key is refused and nothing is created", %{parent: p} do
      dir = prepared(p, master: false)
      put_dek(dir, "one", :crypto.strong_rand_bytes(32))
      assert_rule(KeyDir.create_master_key(dir), :holds_wrapped_keys)
      refute File.exists?(master_path(dir))

      File.write!(Path.join(subjects(dir), "stray.tombstone"), "{}")
      File.rm!(Path.join(subjects(dir), "one.dek"))
      assert_rule(KeyDir.create_master_key(dir), :holds_wrapped_keys)
      refute File.exists?(master_path(dir))
    end

    test "the directory rules apply before anything is created", %{parent: p} do
      good = prepared(p, master: false)
      assert :ok = KeyDir.create_master_key(good)

      unique = "samen_kd_create_#{System.unique_integer([:positive])}"
      tmp_target = Path.join(System.tmp_dir!(), unique)
      assert_rule(KeyDir.create_master_key(tmp_target), :temporary)
      refute File.exists?(tmp_target)

      assert_rule(KeyDir.create_master_key(nil), :not_configured)
      assert_rule(KeyDir.create_master_key("rel/dir"), :relative)
      assert_rule(KeyDir.create_master_key(Path.join(p, "absent")), :not_directory)

      open = prepared(p, master: false)
      File.chmod!(open, 0o755)
      assert_rule(KeyDir.create_master_key(open), :too_open)
      refute File.exists?(master_path(open))

      owned = prepared(p, master: false)
      assert_rule(KeyDir.create_master_key(owned, uid: File.stat!(owned).uid + 1), :wrong_owner)
      refute File.exists?(master_path(owned))

      sub_open = prepared(p, master: false)
      put_dek(sub_open, "one", :crypto.strong_rand_bytes(32))
      File.chmod!(subjects(sub_open), 0o755)
      assert_rule(KeyDir.create_master_key(sub_open), :subjects_too_open)
      refute File.exists?(master_path(sub_open))

      ephemeral = prepared(p, master: false)
      {:ok, real} = KeyDir.realpath(ephemeral)
      info = mountinfo(p, [mount_line(real, "tmpfs")])
      assert_rule(KeyDir.create_master_key(ephemeral, mountinfo: info), :ephemeral_mount)
      refute File.exists?(master_path(ephemeral))
    end

    test "an empty subjects/ that is open to others is closed to mode 0700 before the key is created", %{parent: p} do
      dir = prepared(p, master: false)
      File.chmod!(subjects(dir), 0o755)
      assert :ok = KeyDir.create_master_key(dir)
      assert mode(subjects(dir)) == 0o700
      assert :ok = KeyDir.check(dir)
    end

    test "a world-writable ancestor is refused", %{parent: p} do
      holder = Path.join(p, "holder")
      File.mkdir_p!(holder)
      dir = prepared(holder, master: false)
      File.chmod!(holder, 0o777)
      assert_rule(KeyDir.create_master_key(dir), :world_writable_parent)
      refute File.exists?(master_path(dir))
    end

    test "eight concurrent creators: exactly one succeeds, the key is 32 bytes with mode 0600", %{parent: p} do
      for _round <- 1..10 do
        dir = prepared(p, master: false)
        File.rm_rf!(subjects(dir))
        parent = self()

        tasks =
          for _ <- 1..8 do
            Task.async(fn ->
              send(parent, {:ready, self()})

              receive do
                :go -> KeyDir.create_master_key(dir)
              end
            end)
          end

        for _ <- 1..8, do: assert_receive({:ready, _})
        for t <- tasks, do: send(t.pid, :go)
        results = Enum.map(tasks, &Task.await(&1, 30_000))

        assert Enum.count(results, &(&1 == :ok)) == 1
        assert Enum.all?(results -- [:ok], &match?({:error, :exists, _}, &1)), inspect(results)
        assert byte_size(File.read!(master_path(dir))) == 32
        assert mode(master_path(dir)) == 0o600
        assert :ok = KeyDir.check(dir)
      end
    end

    test "create_master_key!/2 returns :ok and raises the refusal message", %{parent: p} do
      dir = prepared(p, master: false)
      assert :ok = KeyDir.create_master_key!(dir)
      err = assert_raise RuntimeError, fn -> KeyDir.create_master_key!(dir) end
      assert err.message =~ "master.key"
      assert_raise RuntimeError, fn -> KeyDir.create_master_key!("rel") end
    end
  end
end
