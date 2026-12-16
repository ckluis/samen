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
  import ExUnit.CaptureLog

  alias Samen.Kms.Crypto
  alias Samen.Kms.KeyDir

  @base Path.join(Mix.Project.build_path(), "kms_key_dir_test")

  # Positive controls must pass from any checkout location (under a temp root, on an overlay root): the checks that
  # judge the location are given seams (`temp_roots`, `mountinfo`, `trusted_root`), and the tests of those rules pass
  # their own. `KeyDir.check/2` called with NO options is tested against real refusals below.
  defp check(dir, extra \\ []), do: KeyDir.check(dir, Keyword.merge(Process.get(:base_opts), extra))
  defp create(dir, extra \\ []), do: KeyDir.create_master_key(dir, Keyword.merge(Process.get(:base_opts), extra))

  setup do
    parent = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o755)
    ext4 = Path.join(parent, "mountinfo_ext4")
    File.write!(ext4, "36 35 98:0 / / rw,noatime - ext4 src rw\n")
    Process.put(:base_opts, temp_roots: [], code_roots: [], mountinfo: ext4, trusted_root: parent)

    saved = for k <- ["TMPDIR", "TEMP", "TMP", "PATH", "RELEASE_ROOT"], do: {k, System.get_env(k)}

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
      assert {:ok, _} = check(prepared(p))
    end

    test "a prepared directory whose wrapped keys open under its master key is accepted", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      put_dek(dir, "sys:bidx", master)
      put_dek(dir, "other", master)
      assert {:ok, _} = check(dir)
    end
  end

  describe "not configured / relative" do
    test "an unset or empty directory is refused", %{parent: p} do
      assert {:ok, _} = check(prepared(p))
      assert_rule(check(nil), :not_configured)
      assert_rule(check(""), :not_configured)
    end

    test "a relative directory is refused", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)
      assert_rule(check("keys/relative"), :relative)
      assert_rule(check("./keys"), :relative)
    end
  end

  describe "the application's code root" do
    test "a directory inside the code root is refused: a new release replaces that tree; the same directory elsewhere passes", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)
      assert_rule(check(dir, code_roots: [p]), :code_root)
      assert_rule(check(dir, code_roots: [dir]), :code_root)
      assert {:ok, _} = check(dir, code_roots: [Path.join(p, "elsewhere")])
      # a path that only shares a prefix with the root is not inside it
      assert {:ok, _} = check(dir, code_roots: [dir <> "x"])
    end

    test "the default code roots are the VM's root directory and RELEASE_ROOT", %{parent: p} do
      dir = prepared(p)
      opts = Keyword.delete(Process.get(:base_opts), :code_roots)
      assert {:ok, _} = KeyDir.check(dir, opts)

      System.put_env("RELEASE_ROOT", p)
      assert_rule(KeyDir.check(dir, opts), :code_root)
      System.put_env("RELEASE_ROOT", Path.join(p, "elsewhere"))
      assert {:ok, _} = KeyDir.check(dir, opts)
      System.delete_env("RELEASE_ROOT")

      # no options at all: the Erlang root of this VM is a code root, so a directory inside it is refused
      assert_rule(KeyDir.check(Path.join(to_string(:code.root_dir()), "samen_kd_keys")), :code_root)
    end

    test "the filesystem root as a code root names nothing (it would refuse every directory)", %{parent: p} do
      assert {:ok, _} = check(prepared(p), code_roots: ["/"])
    end
  end

  describe "temporary storage" do
    test "directories under the temporary roots are refused, including paths that do not exist yet", %{parent: p} do
      assert {:ok, _} = check(prepared(p))
      unique = "samen_kd_absent_#{System.unique_integer([:positive])}"

      # No options: the default temporary roots, whatever the checkout's own location.
      for root <- [System.tmp_dir!(), "/tmp", "/var/tmp", "/dev/shm"] do
        assert_rule(KeyDir.check(Path.join(root, unique)), :temporary)
      end

      assert_rule(KeyDir.check("/tmp"), :temporary)
      assert_rule(KeyDir.check("/var/tmp/"), :temporary)
    end

    test "each fixed root names a temporary root on its own", %{parent: p} do
      assert {:ok, _} = check(prepared(p))
      unique = "samen_kd_fixed_#{System.unique_integer([:positive])}"
      assert KeyDir.fixed_temp_roots() == ["/tmp", "/var/tmp", "/dev/shm"]

      for root <- KeyDir.fixed_temp_roots() do
        assert_rule(check(Path.join(root, unique), temp_roots: [root]), :temporary)
        others = KeyDir.fixed_temp_roots() -- [root]
        assert_rule(check(Path.join(root, unique), temp_roots: others), :not_directory)
      end
    end

    test "a path that only shares a prefix with a temporary root is not temporary", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir, temp_roots: [dir <> "x"])
      assert_rule(check(dir <> "/subjects/deeper", temp_roots: [dir]), :temporary)
    end

    test "TMPDIR, TEMP and TMP each name a temporary root, whether or not the directory exists", %{parent: p} do
      good = prepared(p)
      decoy = prepared(p, master: false)
      assert {:ok, _} = check(good)

      for var <- ["TMPDIR", "TEMP", "TMP"] do
        for other <- ["TMPDIR", "TEMP", "TMP"], do: System.put_env(other, decoy)
        ghost = Path.join(p, "ghost_#{var}")
        System.put_env(var, ghost)
        env_roots = [temp_roots: KeyDir.env_temp_roots()]
        assert_rule(check(Path.join(ghost, "keys"), env_roots), :temporary)
        assert {:ok, _} = check(good, env_roots)
        System.put_env(var, p)
        assert_rule(check(good, temp_roots: KeyDir.env_temp_roots()), :temporary)
      end
    end

    test "a TMPDIR of / does not make every directory temporary", %{parent: p} do
      good = prepared(p)
      System.put_env("TMPDIR", "/")
      assert {:ok, _} = check(good, temp_roots: KeyDir.env_temp_roots())
    end

    test "a symlink into the temporary directory is refused, a symlink elsewhere is followed", %{parent: p} do
      good = prepared(p)
      link = Path.join(p, "to_tmp")
      :ok = File.ln_s(System.tmp_dir!(), link)
      tmp = [temp_roots: [System.tmp_dir!()]]
      assert_rule(check(Path.join(link, "keys"), tmp), :temporary)
      assert_rule(check(link, tmp), :temporary)

      ok_link = Path.join(p, "to_good")
      :ok = File.ln_s(good, ok_link)
      assert {:ok, _} = check(ok_link)
    end

    test "a chain of symlinks with .. components resolves to the real location", %{parent: p} do
      good = prepared(p)
      hop = Path.join(p, "hop")
      :ok = File.ln_s(Path.join(System.tmp_dir!(), "x"), hop)
      assert_rule(check(Path.join([hop, "..", "y"]), temp_roots: [System.tmp_dir!()]), :temporary)

      rel = Path.join(p, "rel")
      :ok = File.ln_s(Path.basename(good), rel)
      assert {:ok, _} = check(rel)
      assert {:ok, _} = check(Path.join([p, "nothing", "..", Path.basename(good)]))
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
      links |> Enum.zip(tl(links) ++ [real]) |> Enum.each(fn {l, t} -> :ok = File.ln_s(Path.basename(t), l) end)
      assert {:error, :eloop} = KeyDir.realpath(hd(links))
      assert {:ok, _} = KeyDir.realpath(Enum.at(links, 10))

      assert_rule(check(loop), :not_directory)
    end
  end

  describe "ancestors" do
    test "a world-writable ancestor is refused; the same directory under a 0755 ancestor is accepted", %{parent: p} do
      holder = Path.join(p, "holder")
      File.mkdir_p!(holder)
      good = prepared(holder)
      File.chmod!(holder, 0o755)
      assert {:ok, _} = check(good)

      for m <- [0o777, 0o757, 0o703, 0o1777] do
        File.chmod!(holder, m)
        assert_rule(check(good), :world_writable_parent)
      end

      File.chmod!(holder, 0o775)
      assert {:ok, _} = check(good)
    end

    test "the key directory itself is judged by its own mode, not as an ancestor", %{parent: p} do
      dir = prepared(p)
      File.chmod!(dir, 0o703)
      assert_rule(check(dir), :too_open)
    end
  end

  describe "the directory itself" do
    test "a path that is not a directory is refused", %{parent: p} do
      good = prepared(p)
      assert {:ok, _} = check(good)
      file = Path.join(p, "afile")
      File.write!(file, "x")
      File.chmod!(file, 0o700)
      assert_rule(check(file), :not_directory)
      assert_rule(check(Path.join(p, "does_not_exist")), :not_directory)
    end

    test "a directory owned by another user is refused; the same directory under its owner is accepted", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      assert {:ok, _} = check(dir, uid: owner)
      assert_rule(check(dir, uid: owner + 1), :wrong_owner)
    end

    test "an unknown process user is refused", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)
      message = assert_rule(check(dir, uid: :unknown), :owner_unknown)
      assert message =~ "/proc/self/status"
      assert message =~ "/usr/bin/id -u"
      assert message =~ "Make one of them available"
    end

    test "the process user is the effective uid of the process status, else id -u, else unknown", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      absent = Path.join(p, "no_such_status")

      # real uid 1, effective uid = the directory owner: the effective uid is the one the kernel uses for file access
      status = Path.join(p, "status")
      File.write!(status, "Name:\tbeam\nUid:\t1\t#{owner}\t#{owner}\t#{owner}\nGid:\t5\t5\t5\t5\n")
      assert KeyDir.process_uid(proc_status: status) == {:ok, owner}
      assert {:ok, _} = check(dir, proc_status: status)

      File.write!(status, "Uid:\t#{owner}\t#{owner + 1}\t#{owner}\t#{owner}\n")
      assert KeyDir.process_uid(proc_status: status) == {:ok, owner + 1}
      assert_rule(check(dir, proc_status: status), :wrong_owner)

      # no status file: /usr/bin/id -u
      assert KeyDir.process_uid(proc_status: absent) == {:ok, owner}
      assert {:ok, _} = check(dir, proc_status: absent)

      # a status file without a Uid line falls back to id as well
      File.write!(status, "Name:\tbeam\n")
      assert KeyDir.process_uid(proc_status: status) == {:ok, owner}

      # neither source: unknown
      none = [proc_status: absent, id_command: Path.join(p, "no_such_id")]
      assert KeyDir.process_uid(none) == :unknown
      assert_rule(check(dir, none), :owner_unknown)
    end

    test "a refusal for the wrong owner names the path and both uids", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      {:ok, real} = KeyDir.realpath(dir)
      message = assert_rule(check(dir, uid: owner + 7), :wrong_owner)
      assert message =~ real
      assert message =~ "uid #{owner}"
      assert message =~ "uid #{owner + 7}"
    end

    test "a directory open to group or others is refused", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)

      for m <- [0o770, 0o750, 0o710, 0o740, 0o707, 0o705, 0o701, 0o704] do
        File.chmod!(dir, m)
        assert_rule(check(dir), :too_open)
      end

      File.chmod!(dir, 0o700)
      assert {:ok, _} = check(dir)
    end

    test "a directory the owner cannot list, write and search is refused with its path and mode", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      assert {:ok, _} = check(dir)

      for {m, shown} <- [{0o300, "0300"}, {0o100, "0100"}, {0o000, "0000"}, {0o500, "0500"}, {0o600, "0600"}] do
        File.chmod!(dir, m)
        message = assert_rule(check(dir), :not_accessible)
        assert message =~ real
        assert message =~ "mode #{shown}"
      end

      File.chmod!(dir, 0o700)
      assert {:ok, _} = check(dir)
    end
  end

  describe "ephemeral mounts" do
    test "tmpfs, ramfs, overlay and aufs mounts are refused; ext4 and xfs are accepted", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)

      for fs <- ["tmpfs", "ramfs", "overlay", "aufs"] do
        info = mountinfo(p, [mount_line("/", "ext4"), mount_line(real, fs)])
        assert_rule(check(dir, mountinfo: info), :ephemeral_mount)
      end

      for fs <- ["ext4", "xfs", "nfs4"] do
        info = mountinfo(p, [mount_line("/", "tmpfs"), mount_line(real, fs)])
        assert {:ok, _} = check(dir, mountinfo: info)
      end
    end

    test "the longest mount point decides; the last listing of one mount point decides", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      parent = Path.dirname(real)

      assert {:ok, _} =
               check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(real, "ext4"), mount_line(parent, "tmpfs")]))

      assert {:ok, _} = check(dir, mountinfo: mountinfo(p, [mount_line(parent, "tmpfs"), mount_line(real, "ext4")]))
      assert_rule(check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(parent, "tmpfs")])), :ephemeral_mount)
      assert_rule(check(dir, mountinfo: mountinfo(p, [mount_line(real, "ext4"), mount_line(real, "tmpfs")])), :ephemeral_mount)
      assert {:ok, _} = check(dir, mountinfo: mountinfo(p, [mount_line(real, "tmpfs"), mount_line(real, "ext4")]))
    end

    test "a mount at the root applies to every directory under it", %{parent: p} do
      dir = prepared(p)
      assert_rule(check(dir, mountinfo: mountinfo(p, [mount_line("/", "overlay")])), :ephemeral_mount)
      assert {:ok, _} = check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4")]))
    end

    test "a mount point that only shares a name prefix does not apply; escaped spaces decode", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      assert {:ok, _} = check(dir, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(real <> "2", "tmpfs")]))

      spaced = Path.join(p, "with space")
      File.mkdir_p!(spaced)
      File.chmod!(spaced, 0o755)
      inner = prepared(spaced)
      {:ok, spaced_real} = KeyDir.realpath(spaced)
      escaped = String.replace(spaced_real, " ", "\\040")
      assert_rule(check(inner, mountinfo: mountinfo(p, [mount_line("/", "ext4"), mount_line(escaped, "tmpfs")])), :ephemeral_mount)
    end

    test "an unreadable or malformed mount table is skipped", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir, mountinfo: Path.join(p, "absent"))
      assert {:ok, _} = check(dir, mountinfo: mountinfo(p, ["garbage", "1 2 3", "a b c d e f g - "]))
    end
  end

  describe "subjects/" do
    test "a missing or non-directory subjects/ is refused", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)
      File.rm_rf!(subjects(dir))
      assert_rule(check(dir), :subjects_missing)
      File.write!(subjects(dir), "x")
      assert_rule(check(dir), :subjects_missing)
    end

    test "a symbolic link in place of subjects/ is refused", %{parent: p} do
      dir = prepared(p)
      elsewhere = Path.join(p, "elsewhere_subjects")
      File.mkdir_p!(elsewhere)
      File.chmod!(elsewhere, 0o700)
      File.rm_rf!(subjects(dir))
      :ok = File.ln_s(elsewhere, subjects(dir))
      assert_rule(check(dir), :subjects_missing)
    end

    test "a subjects/ the owner cannot list, write and search is refused, whatever else is wrong", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      put_dek(dir, "one", :crypto.strong_rand_bytes(32))

      for {m, shown} <- [{0o300, "0300"}, {0o100, "0100"}, {0o000, "0000"}, {0o500, "0500"}] do
        File.chmod!(subjects(dir), m)
        message = assert_rule(check(dir), :subjects_not_accessible)
        assert message =~ Path.join(real, "subjects")
        assert message =~ "mode #{shown}"
      end

      # a wrong-size master.key is not given the "may be removed" advice when subjects/ cannot be listed
      File.write!(master_path(dir), "short")
      File.chmod!(subjects(dir), 0o300)
      message = assert_rule(check(dir), :subjects_not_accessible)
      refute message =~ "removed"
      File.chmod!(subjects(dir), 0o700)
    end

    test "a subjects/ open to group or others is refused", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)

      for m <- [0o770, 0o750, 0o710, 0o707, 0o705, 0o701, 0o704, 0o740] do
        File.chmod!(subjects(dir), m)
        assert_rule(check(dir), :subjects_too_open)
      end
    end
  end

  describe "master.key" do
    test "a missing master.key is refused; the message says to restore from backup when wrapped keys exist", %{parent: p} do
      empty = prepared(p, master: false)
      msg = assert_rule(check(empty), :master_missing)
      refute msg =~ "backup"

      held = prepared(p)
      master = File.read!(master_path(held))
      put_dek(held, "one", master)
      put_dek(held, "two", master)
      File.write!(Path.join(subjects(held), "gone.tombstone"), "{}")
      File.rm!(master_path(held))
      msg = assert_rule(check(held), :master_missing)
      assert msg =~ "restore master.key from"
      assert msg =~ "2 "
    end

    test "master.key must be a regular file", %{parent: p} do
      dir = prepared(p)
      real = File.read!(master_path(dir))
      File.rm!(master_path(dir))
      File.mkdir!(master_path(dir))
      assert_rule(check(dir), :master_not_regular)
      File.rm_rf!(master_path(dir))

      target = Path.join(dir, "elsewhere.key")
      File.write!(target, real)
      File.chmod!(target, 0o600)
      :ok = File.ln_s(target, master_path(dir))
      assert_rule(check(dir), :master_not_regular)
    end

    test "master.key owned by another user is refused", %{parent: p} do
      dir = prepared(p)
      owner = File.stat!(dir).uid
      assert {:ok, _} = check(dir, uid: owner, master_uid: owner)
      assert_rule(check(dir, uid: owner, master_uid: owner + 1), :master_wrong_owner)
    end

    test "master.key open to group or others is refused", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)

      for m <- [0o640, 0o604, 0o660, 0o606, 0o644, 0o620, 0o602, 0o601, 0o610] do
        File.chmod!(master_path(dir), m)
        assert_rule(check(dir), :master_too_open)
      end

      File.chmod!(master_path(dir), 0o400)
      assert {:ok, _} = check(dir)
    end

    test "a master.key the owner cannot read is refused with its path and mode", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)

      for {m, shown} <- [{0o200, "0200"}, {0o300, "0300"}, {0o000, "0000"}] do
        File.chmod!(master_path(dir), m)
        message = assert_rule(check(dir), :master_unreadable)
        assert message =~ Path.join(real, "master.key")
        assert message =~ "mode #{shown}"
        assert message =~ "0600"
      end

      File.chmod!(master_path(dir), 0o600)
      assert {:ok, _} = check(dir)
    end

    test "master.key must be exactly 32 bytes", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir)

      for size <- [0, 1, 31, 33, 64] do
        File.write!(master_path(dir), :crypto.strong_rand_bytes(size))
        assert_rule(check(dir), :master_wrong_size)
      end
    end

    test "a size refusal names the path, the size and the expected size; with no wrapped keys it may be removed", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      File.write!(master_path(dir), "short")
      message = assert_rule(check(dir), :master_wrong_size)
      assert message =~ Path.join(real, "master.key")
      assert message =~ "5 bytes"
      assert message =~ "exactly 32"
      assert message =~ "removed and the key created again"
      refute message =~ "restore"

      put_dek(dir, "one", :crypto.strong_rand_bytes(32))
      message = assert_rule(check(dir), :master_wrong_size)
      assert message =~ "restore master.key from your backup"
      refute message =~ "removed and the key created again"
    end

    test "a mode refusal names the path, the mode and the expected mode", %{parent: p} do
      dir = prepared(p)
      {:ok, real} = KeyDir.realpath(dir)
      File.chmod!(dir, 0o750)
      message = assert_rule(check(dir), :too_open)
      assert message =~ real
      assert message =~ "mode 0750"
      assert message =~ "0700"
      File.chmod!(dir, 0o700)
      File.chmod!(master_path(dir), 0o644)
      message = assert_rule(check(dir), :master_too_open)
      assert message =~ Path.join(real, "master.key")
      assert message =~ "mode 0644"
      assert message =~ "0600"
    end

    test "the wrapped-key size the check expects is the size Crypto.wrap/2 produces" do
      assert byte_size(Crypto.wrap(:crypto.strong_rand_bytes(32), Crypto.generate_dek())) == 60
    end

    test "a wrapped key that opens under master.key passes; none opening is a mismatch", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      stranger = :crypto.strong_rand_bytes(32)

      put_dek(dir, "sys:bidx", stranger)
      message = assert_rule(check(dir), :master_mismatch)
      assert message =~ "master.key"

      put_dek(dir, "sys:bidx", master)
      assert {:ok, _} = check(dir)

      put_dek(dir, "zzz", stranger)
      assert {:ok, _} = check(dir)
    end

    test "one sampled key that opens is enough: the check passes when any well-formed sampled key opens", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      stranger = :crypto.strong_rand_bytes(32)
      put_dek(dir, "sys:bidx", stranger)
      put_dek(dir, "zzz", master)
      assert {:ok, _} = check(dir)
    end

    test "without sys:bidx any wrapped key stands in; tombstones and other files are not wrapped keys", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      File.write!(Path.join(subjects(dir), "a.tombstone"), "{}")
      File.write!(Path.join(subjects(dir), "note.txt"), "x")
      assert {:ok, _} = check(dir)

      put_dek(dir, "alpha", master)
      assert {:ok, _} = check(dir)

      put_dek(dir, "alpha", :crypto.strong_rand_bytes(32))
      assert_rule(check(dir), :master_mismatch)
    end

    test "malformed wrapped keys are counted and named in a warning, never read as a mismatch", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))

      # the only sampled key is empty: no well-formed key to judge, so the check passes and says what it saw
      File.write!(Path.join(subjects(dir), "sys:bidx.dek"), "")
      log = capture_log(fn -> assert {:ok, _} = check(dir) end)
      assert log =~ "1 wrapped key file(s)"
      assert log =~ "sys:bidx.dek"
      refute log =~ "more)"

      # a short file next to a well-formed key that opens
      File.write!(Path.join(subjects(dir), "short.dek"), "not a wrapped key")
      put_dek(dir, "good", master)
      log = capture_log(fn -> assert {:ok, _} = check(dir) end)
      assert log =~ "2 wrapped key file(s)"
      assert log =~ "short.dek"
      refute log =~ "good.dek"

      # a malformed file does not hide a well-formed key that does not open
      File.rm!(Path.join(subjects(dir), "good.dek"))
      File.write!(Path.join(subjects(dir), "sys:bidx.dek"), Crypto.wrap(:crypto.strong_rand_bytes(32), Crypto.generate_dek()))
      capture_log(fn -> assert_rule(check(dir), :master_mismatch) end)
    end

    test "an unreadable wrapped-key file is malformed; the log carries no key material", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      put_dek(dir, "good", master)
      locked = Path.join(subjects(dir), "locked.dek")
      put_dek(dir, "locked", master)
      File.chmod!(locked, 0o000)
      on_exit(fn -> File.chmod(locked, 0o600) end)

      log = capture_log(fn -> assert {:ok, _} = check(dir) end)
      assert log =~ "locked.dek"
      refute log =~ Base.encode64(master)
      refute log =~ Base.encode16(master)
    end

    test "the named list is bounded and the log says how many entries were examined", %{parent: p} do
      dir = prepared(p)
      for i <- 1..30, do: File.write!(Path.join(subjects(dir), "n#{String.pad_leading("#{i}", 2, "0")}.dek"), "")
      File.write!(Path.join(subjects(dir), "sys:bidx.dek"), "")
      log = capture_log(fn -> assert {:ok, _} = check(dir) end)
      assert log =~ "31 wrapped key file(s)"
      assert log =~ "(and 26 more)"
      assert log =~ "examined 31"
      assert KeyDir.sample_size() == 8
      assert KeyDir.scan_cap() == 400
    end

    test "malformed files do not use up the sample: well-formed keys are still judged", %{parent: p} do
      dir = prepared(p)
      stranger = :crypto.strong_rand_bytes(32)
      # the malformed names sort first, so a sample taken from the first names would be all malformed
      for i <- 1..12, do: File.write!(Path.join(subjects(dir), "a#{String.pad_leading("#{i}", 2, "0")}.dek"), "")
      for i <- 1..20, do: put_dek(dir, "z#{String.pad_leading("#{i}", 2, "0")}", stranger)
      capture_log(fn -> assert_rule(check(dir), :master_mismatch) end)

      master = File.read!(master_path(dir))
      put_dek(dir, "z05", master)
      capture_log(fn -> assert {:ok, _} = check(dir) end)
    end

    test "the verdict depends on the directory's contents, never on the order the file system lists them", %{parent: p} do
      stranger = :crypto.strong_rand_bytes(32)
      name = fn i -> "k" <> String.pad_leading("#{i}", 2, "0") end

      # `opener`: the number of the one well-formed key that opens; the 5 malformed names sort before every key
      build = fn opener ->
        dir = prepared(p)
        master = File.read!(master_path(dir))
        for i <- 1..5, do: File.write!(Path.join(subjects(dir), "a0#{i}.dek"), "")
        for i <- 1..20, do: put_dek(dir, name.(i), if(i == opener, do: master, else: stranger))
        dir
      end

      # a fixed permutation per salt, never a random one
      shuffled = fn salt -> &Enum.sort_by(&1, fn n -> :erlang.phash2({n, salt}) end) end

      orders = [
        sorted: &Enum.sort/1,
        reversed: &(&1 |> Enum.sort() |> Enum.reverse()),
        shuffled_1: shuffled.(1),
        shuffled_2: shuffled.(2),
        shuffled_3: shuffled.(3)
      ]

      listing = fn order -> fn path -> with {:ok, entries} <- File.ls(path), do: {:ok, order.(entries)} end end

      # k03 is among the 8 lowest well-formed names (k01..k08): every listing order opens it
      inside = build.(3)

      for {label, order} <- orders do
        capture_log(fn -> assert {:ok, _} = check(inside, list_dir: listing.(order)), "order #{label}" end)
      end

      # k09 is the 9th lowest well-formed name: outside the sample, every listing order refuses
      outside = build.(9)

      for {label, order} <- orders do
        capture_log(fn ->
          assert {:error, :master_mismatch, _} = check(outside, list_dir: listing.(order)), "order #{label}"
        end)
      end
    end

    test "the scan examines a bounded number of entries; with none well-formed it passes and says so", %{parent: p} do
      dir = prepared(p)
      cap = KeyDir.scan_cap()
      for i <- 1..(cap + 100), do: File.write!(Path.join(subjects(dir), "m#{String.pad_leading("#{i}", 4, "0")}.dek"), "")
      log = capture_log(fn -> assert {:ok, _} = check(dir) end)
      assert log =~ "#{cap} wrapped key file(s)"
      assert log =~ "examined #{cap}"
    end

    test "no more than the sample size is ever read", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))

      for i <- 1..20 do
        name = "r#{String.pad_leading("#{i}", 2, "0")}"
        put_dek(dir, name, master)
        file = Path.join(subjects(dir), name <> ".dek")
        File.chmod!(file, 0o000)
        on_exit(fn -> File.chmod(file, 0o600) end)
      end

      # 20 well-formed but unreadable files: exactly the sample is read, and each read failure is counted
      log = capture_log(fn -> assert {:ok, _} = check(dir) end)
      assert log =~ "#{KeyDir.sample_size()} wrapped key file(s)"
      refute log =~ "20 wrapped key file(s)"
    end

    test "sys:bidx.dek is always sampled, even among many other well-formed keys", %{parent: p} do
      dir = prepared(p)
      master = File.read!(master_path(dir))
      for i <- 1..30, do: put_dek(dir, "a#{String.pad_leading("#{i}", 2, "0")}", :crypto.strong_rand_bytes(32))
      put_dek(dir, "sys:bidx", master)
      assert {:ok, _} = check(dir)
    end
  end

  describe "create_master_key/2" do
    test "creates subjects/ and a 32-byte master.key (mode 0600) once; the result passes check/2", %{parent: p} do
      dir = Path.join(p, "fresh")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)

      assert :ok = create(dir)
      assert byte_size(File.read!(master_path(dir))) == 32
      assert mode(master_path(dir)) == 0o600
      assert mode(subjects(dir)) == 0o700
      assert {:ok, _} = check(dir)
    end

    test "a second call refuses and leaves the existing key bytes untouched", %{parent: p} do
      dir = prepared(p, master: false)
      assert :ok = create(dir)
      before = File.read!(master_path(dir))
      assert_rule(create(dir), :exists)
      assert File.read!(master_path(dir)) == before

      held = prepared(p)
      keep = File.read!(master_path(held))
      assert_rule(create(held), :exists)
      assert File.read!(master_path(held)) == keep
      put_dek(held, "one", keep)
      assert_rule(create(held), :exists)
      assert File.read!(master_path(held)) == keep
    end

    test "a directory that holds wrapped keys without a master key is refused and nothing is created", %{parent: p} do
      dir = prepared(p, master: false)
      put_dek(dir, "one", :crypto.strong_rand_bytes(32))
      assert_rule(create(dir), :holds_wrapped_keys)
      refute File.exists?(master_path(dir))

      File.write!(Path.join(subjects(dir), "stray.tombstone"), "{}")
      File.rm!(Path.join(subjects(dir), "one.dek"))
      message = assert_rule(create(dir), :holds_wrapped_keys)
      assert message =~ "existing deployment"
      refute message =~ "wrapped"
      refute File.exists?(master_path(dir))
    end

    test "an existing subjects/ that cannot be listed is refused and nothing is created", %{parent: p} do
      dir = prepared(p, master: false)
      File.chmod!(subjects(dir), 0o000)
      message = assert_rule(create(dir), :subjects_unreadable)
      assert message =~ "mode 0000"
      refute File.exists?(master_path(dir))
      File.chmod!(subjects(dir), 0o700)
    end

    test "the directory rules apply before anything is created", %{parent: p} do
      good = prepared(p, master: false)
      assert :ok = create(good)

      unique = "samen_kd_create_#{System.unique_integer([:positive])}"
      tmp_target = Path.join(System.tmp_dir!(), unique)
      assert_rule(KeyDir.create_master_key(tmp_target), :temporary)
      refute File.exists?(tmp_target)

      assert_rule(create(nil), :not_configured)
      assert_rule(create("rel/dir"), :relative)
      assert_rule(create(Path.join(p, "absent")), :not_directory)

      open = prepared(p, master: false)
      File.chmod!(open, 0o755)
      assert_rule(create(open), :too_open)
      refute File.exists?(master_path(open))

      owned = prepared(p, master: false)
      assert_rule(create(owned, uid: File.stat!(owned).uid + 1), :wrong_owner)
      refute File.exists?(master_path(owned))

      sub_open = prepared(p, master: false)
      put_dek(sub_open, "one", :crypto.strong_rand_bytes(32))
      File.chmod!(subjects(sub_open), 0o755)
      assert_rule(create(sub_open), :subjects_too_open)
      refute File.exists?(master_path(sub_open))

      ephemeral = prepared(p, master: false)
      {:ok, real} = KeyDir.realpath(ephemeral)
      info = mountinfo(p, [mount_line(real, "tmpfs")])
      assert_rule(create(ephemeral, mountinfo: info), :ephemeral_mount)
      refute File.exists?(master_path(ephemeral))
    end

    test "an empty subjects/ that is open to others is closed to mode 0700 before the key is created", %{parent: p} do
      dir = prepared(p, master: false)
      File.chmod!(subjects(dir), 0o755)
      assert :ok = create(dir)
      assert mode(subjects(dir)) == 0o700
      assert {:ok, _} = check(dir)
    end

    test "a world-writable ancestor is refused", %{parent: p} do
      holder = Path.join(p, "holder")
      File.mkdir_p!(holder)
      dir = prepared(holder, master: false)
      File.chmod!(holder, 0o777)
      assert_rule(create(dir), :world_writable_parent)
      refute File.exists?(master_path(dir))
    end

    test "eight concurrent creators: exactly one succeeds, the key is 32 bytes with mode 0600", %{parent: p} do
      for _round <- 1..10 do
        dir = prepared(p, master: false)
        File.rm_rf!(subjects(dir))
        parent = self()
        opts = Process.get(:base_opts)

        tasks =
          for _ <- 1..8 do
            Task.async(fn ->
              send(parent, {:ready, self()})

              receive do
                :go -> KeyDir.create_master_key(dir, opts)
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
        assert {:ok, _} = check(dir)
      end
    end

    test "the key is read back after it is written; a key that does not read back is removed and refused", %{parent: p} do
      dir = prepared(p, master: false)
      tamper = fn path -> File.write!(path, "short") end
      assert_rule(create(dir, after_write: tamper), :write_failed)
      refute File.exists?(master_path(dir))
      assert :ok = create(dir, after_write: fn path -> assert File.read!(path) |> byte_size() == 32 end)
    end

    test "create_master_key!/2 returns :ok and raises the refusal message", %{parent: p} do
      dir = prepared(p, master: false)
      opts = Process.get(:base_opts)
      assert :ok = KeyDir.create_master_key!(dir, opts)
      err = assert_raise RuntimeError, fn -> KeyDir.create_master_key!(dir, opts) end
      assert err.message =~ "master.key"
      assert_raise RuntimeError, fn -> KeyDir.create_master_key!("rel") end
    end
  end

  describe "hard links" do
    test "a key directory on a file system without hard links is refused, naming the path and the requirement", %{parent: p} do
      dir = prepared(p)
      no_links = fn _from, _to -> {:error, :enotsup} end

      message = assert_rule(check(dir, link: no_links), :no_hard_links)
      assert message =~ Path.join(Path.basename(dir), "subjects")
      assert message =~ "the key directory must be on a file system that supports hard links"
      assert message =~ "enotsup"

      # control: the same directory is accepted, and the probe leaves nothing in subjects/
      assert {:ok, _} = check(dir)
      assert File.ls!(subjects(dir)) == []
    end

    test "the probe leaves nothing behind when it refuses either", %{parent: p} do
      dir = prepared(p)
      assert_rule(check(dir, link: fn _from, _to -> {:error, :eperm} end), :no_hard_links)
      assert File.ls!(subjects(dir)) == []
    end

    test "a probe file that cannot be created is refused as an unwritable subjects/", %{parent: p} do
      dir = prepared(p)
      message = assert_rule(check(dir, probe_open: fn _path, _modes -> {:error, :erofs} end), :subjects_not_writable)
      assert message =~ Path.join(Path.basename(dir), "subjects")
      assert File.ls!(subjects(dir)) == []
      assert {:ok, _} = check(dir)
    end

    test "the probe links an exclusively created owner-only file to a second temporary name", %{parent: p} do
      dir = prepared(p)
      me = self()

      link = fn from, to ->
        send(me, {:link, from, to, mode(List.to_string(from)), File.stat!(List.to_string(from)).size})
        :file.make_link(from, to)
      end

      open = fn path, modes ->
        send(me, {:modes, modes})
        :file.open(path, modes)
      end

      assert {:ok, _} = check(dir, link: link, probe_open: open)
      assert_received {:modes, modes}
      assert :exclusive in modes
      assert_received {:link, from, to, 0o600, _size}
      from = List.to_string(from)
      to = List.to_string(to)
      assert Path.dirname(from) == subjects(dir)
      assert Path.dirname(to) == subjects(dir)
      assert String.starts_with?(Path.basename(from), ".probe.") and String.ends_with?(from, ".tmp")
      assert String.starts_with?(Path.basename(to), ".probe.") and String.ends_with?(to, ".tmp")
      assert from != to
    end

    test "create_master_key runs the same probe and creates nothing when it refuses", %{parent: p} do
      dir = prepared(p, master: false)
      assert_rule(create(dir, link: fn _from, _to -> {:error, :enotsup} end), :no_hard_links)
      refute File.exists?(master_path(dir))
      assert File.ls!(subjects(dir)) == []

      assert :ok = create(dir)
      assert {:ok, _} = check(dir)
    end

    test "probe and writer leftovers are not wrapped keys: they do not block a first key and the sample ignores them", %{parent: p} do
      dir = prepared(p, master: false)
      File.write!(Path.join(subjects(dir), ".probe.00112233445566778899aabbccddeeff.tmp"), "x")
      File.write!(Path.join(subjects(dir), "a.dek.0123456789abcdef.tmp"), "x")

      assert :ok = create(dir)
      assert {:ok, _} = check(dir)
    end

    test "a passing check removes temporary files older than ten minutes and keeps newer ones", %{parent: p} do
      dir = prepared(p)
      old = Path.join(subjects(dir), "a.dek.0123456789abcdef.tmp")
      old_dir = Path.join(dir, "master.key.0123456789abcdef.tmp")
      recent = Path.join(subjects(dir), "b.tombstone.0123456789abcdef.tmp")
      key = Path.join(subjects(dir), "c.dek.keep")
      for f <- [old, old_dir, recent, key], do: File.write!(f, "x")
      File.touch!(old, {{2020, 1, 1}, {0, 0, 0}})
      File.touch!(old_dir, {{2020, 1, 1}, {0, 0, 0}})

      assert {:ok, _} = check(dir)

      refute File.exists?(old)
      refute File.exists?(old_dir)
      assert File.exists?(recent)
      assert File.exists?(key)
    end
  end

  describe "interrupted erasures" do
    defp tombstoned(dir, id, opts \\ []) do
      File.write!(Path.join(subjects(dir), id <> ".tombstone"), "{}")
      if Keyword.get(opts, :key, true), do: put_dek(dir, id, File.read!(master_path(dir)))
      File.write!(Path.join(subjects(dir), id <> ".dek.0123456789abcdef.tmp"), "x")
      File.write!(Path.join(subjects(dir), id <> ".tombstone.0123456789abcdef.tmp"), "x")
    end

    test "a passing check removes the key and temporary files of every tombstoned subject, and says how many", %{parent: p} do
      dir = prepared(p)
      tombstoned(dir, "erased-one")
      tombstoned(dir, "erased-two")
      put_dek(dir, "alive", File.read!(master_path(dir)))
      File.write!(Path.join(subjects(dir), "alive.dek.0123456789abcdef.tmp"), "x")

      log = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = check(dir) end)

      assert Enum.sort(File.ls!(subjects(dir))) ==
               ["alive.dek", "alive.dek.0123456789abcdef.tmp", "erased-one.tombstone", "erased-two.tombstone"]

      assert log =~ "finished 2 interrupted erasure(s)"
      assert log =~ Path.basename(dir)
      refute log =~ "erased-one"
      refute log =~ "erased-two"

      # a second check has nothing to finish, and says nothing
      log2 = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = check(dir) end)
      refute log2 =~ "interrupted erasure"
    end

    test "the removal is followed by a directory sync", %{parent: p} do
      dir = prepared(p)
      tombstoned(dir, "erased")
      me = self()

      sync = fn path ->
        send(me, {:synced, path, File.exists?(Path.join(subjects(dir), "erased.dek"))})
        :ok
      end

      assert {:ok, _} = check(dir, sync: sync)
      assert_received {:synced, path, false}
      assert Path.basename(path) == "subjects"
    end

    test "a removal that fails refuses the check, naming the directory and not the subject", %{parent: p} do
      dir = prepared(p)
      tombstoned(dir, "erased-secret-id")
      rm = fn path -> if String.ends_with?(path, ".dek"), do: {:error, :eacces}, else: File.rm(path) end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          message = assert_rule(check(dir, rm: rm), :erasure_incomplete)
          assert message =~ Path.basename(dir)
          assert message =~ "eacces"
          refute message =~ "erased-secret-id"
        end)

      assert log =~ "eacces"
      refute log =~ "erased-secret-id"
      assert File.exists?(Path.join(subjects(dir), "erased-secret-id.dek"))

      # control: the same directory is accepted once the removal works
      assert {:ok, _} = check(dir)
    end

    test "a failed directory sync refuses the check", %{parent: p} do
      dir = prepared(p)
      tombstoned(dir, "erased")
      ExUnit.CaptureLog.capture_log(fn -> assert_rule(check(dir, sync: fn _ -> {:error, :eio} end), :erasure_incomplete) end)
    end
  end

  describe "case-sensitive file system" do
    test "a key directory where the upper-cased probe name exists is refused, naming the directory", %{parent: p} do
      dir = prepared(p)
      me = self()

      seen = fn path ->
        send(me, {:looked_up, path})
        {:ok, %File.Stat{}}
      end

      message = assert_rule(check(dir, os: {:unix, :linux}, lookup: seen), :case_insensitive)
      assert message =~ Path.basename(dir)
      assert message =~ "the key directory must be on a case-sensitive file system"
      assert_received {:looked_up, looked}
      assert Path.basename(looked) == String.upcase(Path.basename(looked))
      assert String.starts_with?(Path.basename(looked), ".PROBE.")
      assert File.ls!(subjects(dir)) == []

      # control: when the upper-cased name is not there, the directory is accepted
      assert {:ok, _} = check(dir, os: {:unix, :linux}, lookup: fn _ -> {:error, :enoent} end)
    end

    test "create_master_key runs the same probe and creates nothing when it refuses", %{parent: p} do
      dir = prepared(p, master: false)
      lookup = fn _ -> {:ok, %File.Stat{}} end
      assert_rule(create(dir, os: {:unix, :linux}, lookup: lookup), :case_insensitive)
      refute File.exists?(master_path(dir))
      assert File.ls!(subjects(dir)) == []
      assert :ok = create(dir, os: {:unix, :linux}, lookup: fn _ -> {:error, :enoent} end)
    end

    test "a development host (macOS) is not judged for case sensitivity", %{parent: p} do
      dir = prepared(p)
      assert {:ok, _} = check(dir, os: {:unix, :darwin}, lookup: fn _ -> {:ok, %File.Stat{}} end)
    end
  end

  describe "the sweep of old temporary files" do
    test "removes only names of the store's own temporary files", %{parent: p} do
      dir = prepared(p)
      old = {{2020, 1, 1}, {0, 0, 0}}
      ours = [Path.join(dir, "master.key.0123456789abcdef.tmp"), Path.join(dir, ".probe.0123456789abcdef.tmp"), Path.join(subjects(dir), "a.dek.0123456789abcdef.tmp")]
      foreign = [Path.join(dir, "notes.tmp"), Path.join(subjects(dir), "notes.tmp"), Path.join(dir, "a.dek.0123456789abcdef.tmp")]

      for f <- ours ++ foreign do
        File.write!(f, "x")
        File.touch!(f, old)
      end

      assert {:ok, _} = check(dir)
      for f <- ours, do: refute(File.exists?(f), f)
      for f <- foreign, do: assert(File.exists?(f), f)
    end
  end
end
