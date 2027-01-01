defmodule Samen.FilesScanTest do
  @moduledoc """
  An uploaded file on its way through a scanner: the client of a ClamAV installed elsewhere (against `FakeClamd`, which speaks its
  protocol), the job that scans one file, the sweep that finds the files still waiting, and the question whether a scanner works.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias Samen.Files
  alias Samen.Files.{ScanSweepWorker, ScanWorker}
  alias Samen.Files.Scanner.{ClamAV, Noop, Reject}
  alias Samen.Files.Storage.Local
  alias SamenCore.Support.FakeClamd
  alias SamenCore.Support.NotificationFixture.File, as: FileResource
  alias SamenCore.TestRepo

  @virus "X5O!P%@AP[4\\PZX54(P^)7CC)7}$EICAR" <> "-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*"

  defmodule Failing do
    @behaviour Samen.Files.Scanner
    @impl true
    def scan(_binary, _config), do: {:error, {:backend_down, "/secret/path"}}
  end

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    root = Path.join(System.tmp_dir!(), "files_scan_#{System.unique_integer([:positive])}")
    prev = Application.get_env(:samen_core, Files)

    on_exit(fn ->
      if prev, do: Application.put_env(:samen_core, Files, prev), else: Application.delete_env(:samen_core, Files)
      File.rm_rf!(root)
    end)

    configure = fn extra ->
      base = [file_module: FileResource, repo: TestRepo, storage: Local, storage_config: %{root: root}, allowed_content_types: ["text/plain"]]
      Application.put_env(:samen_core, Files, Keyword.merge(base, extra))
    end

    configure.([])
    %{configure: configure, org_id: Ash.UUID.generate()}
  end

  defp clamd(mode \\ :scan), do: %{address: FakeClamd.address(FakeClamd.start(mode)), timeout: 2_000}

  defp upload!(org_id, bytes) do
    {:ok, file} = Files.upload(%{org_id: org_id}, %{filename: "a.txt", content_type: "text/plain", binary: bytes})
    file
  end

  defp jobs, do: TestRepo.all(from(j in Oban.Job, where: j.worker == "Samen.Files.ScanWorker", order_by: j.id))
  defp run(file), do: ScanWorker.perform(%Oban.Job{args: %{"file_id" => file.id, "org_id" => file.org_id}})
  defp status(file), do: Ash.get!(FileResource, file.id, authorize?: false).status
  defp age(file, seconds), do: TestRepo.query!("UPDATE nef_file SET nef_inserted_at = nef_inserted_at - make_interval(secs => $1) WHERE nef_id = $2", [seconds * 1.0, Ecto.UUID.dump!(file.id)])

  describe "the client of ClamAV" do
    test "CLAMVERDICT a harmless file is clean, and one with a find is infected and logged by the name of the find" do
      config = clamd()
      assert ClamAV.scan("hello", config) == {:ok, :clean}
      assert ClamAV.scan("", config) == {:ok, :clean}
      log = capture_log(fn -> assert ClamAV.scan(@virus, config) == {:ok, :infected} end)
      assert log =~ "Eicar-Signature FOUND"
    end

    test "CLAMCHUNKS a file larger than one chunk arrives whole: a find at its very end is found" do
      config = clamd()
      for size <- [65_536, 65_537, 200_000], do: assert(ClamAV.scan(String.duplicate("a", size), config) == {:ok, :clean})
      capture_log(fn -> assert ClamAV.scan(String.duplicate("a", 131_072) <> @virus, config) == {:ok, :infected} end)
    end

    test "it asks over a socket file too" do
      path = Path.join(System.tmp_dir!(), "clamd_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(path) end)
      FakeClamd.start(:scan, ip: {:local, path})
      assert ClamAV.scan("hello", %{address: path}) == {:ok, :clean}
    end

    test "CLAMCUT an answer that is anything but ClamAV's own OK never makes a file clean" do
      for {answer, reason} <- [
            {"stream: OK", :connection_lost},
            {"stream: OK but\0", :unexpected_answer},
            {"OK\0", :unexpected_answer},
            {"UNKNOWN COMMAND\0", :unexpected_answer},
            {"stream: Can't allocate memory ERROR\0", :unexpected_answer},
            {"\0", :unexpected_answer},
            {"", :connection_lost},
            {String.duplicate("x", 9_000), :unexpected_answer}
          ] do
        assert {answer, ClamAV.scan("hello", clamd({:say, answer}))} == {answer, {:error, reason}}
      end
    end

    test "a file above the limit of ClamAV, a silent server and none at all are errors with a name" do
      assert ClamAV.scan(String.duplicate("a", 500), clamd({:limit, 100})) == {:error, :too_large}
      assert ClamAV.scan("hello", %{clamd(:silent) | timeout: 50}) == {:error, :timeout}

      server = FakeClamd.start()
      address = FakeClamd.address(server)
      :gen_tcp.close(server)
      assert ClamAV.scan("hello", %{address: address}) == {:error, :unreachable}
    end

    test "CLAMADDRESS without a usable address it is not configured" do
      for address <- [nil, "", "localhost", "localhost:", "localhost:0", "localhost:70000", "http://localhost:3310", "a b:1", "relative/path", 3310] do
        assert {address, ClamAV.address(address)} == {address, {:error, :not_configured}}
      end

      assert ClamAV.scan("hello", %{}) == {:error, :not_configured}
      assert ClamAV.address("clam.internal:3310") == {:ok, ~c"clam.internal", 3310}
      assert ClamAV.address("[::1]:3310") == {:ok, {0, 0, 0, 0, 0, 0, 0, 1}, 3310}
      assert ClamAV.address("/run/clamd.ctl") == {:ok, {:local, "/run/clamd.ctl"}, 0}
    end
  end

  describe "a file that comes in" do
    test "SCANENQUEUED it is scanned when the app has a scanner, and only then", ctx do
      upload!(ctx.org_id, "hello")
      assert jobs() == []

      ctx.configure.(scanner: Reject)
      upload!(ctx.org_id, "hello")
      assert jobs() == []

      ctx.configure.(scanner: ClamAV, scanner_config: clamd())
      file = upload!(ctx.org_id, "hello")
      assert file.status == :quarantined
      assert [%{queue: "file_scans", args: args}] = jobs()
      assert args == %{"file_id" => file.id, "org_id" => ctx.org_id}
    end

    test "SCANOPENS after the scan a clean file can be opened, and one with a find cannot", ctx do
      ctx.configure.(scanner: ClamAV, scanner_config: clamd())
      clean = upload!(ctx.org_id, "hello")
      bad = upload!(ctx.org_id, @virus)

      capture_log(fn ->
        assert run(clean) == :ok
        assert run(bad) == :ok
      end)

      assert status(clean) == :active
      assert {:ok, "hello"} = Files.fetch_bytes(%{org_id: ctx.org_id}, Ash.get!(FileResource, clean.id, authorize?: false))
      assert status(bad) == :infected
      assert {:error, :not_previewable} = Files.fetch_bytes(%{org_id: ctx.org_id}, Ash.get!(FileResource, bad.id, authorize?: false))

      %{rows: rows} = TestRepo.query!("SELECT aud_detail FROM aud_event WHERE aud_subject_id = $1", [bad.id])
      assert Enum.any?(rows, fn [detail] -> detail =~ "primitives.file.infected" end)
      refute Enum.any?(rows, fn [detail] -> detail =~ "primitives.file.promoted" end)
    end

    test "SCANAGAIN a scan that could not run is tried again and the file stays locked; the job keeps the name of the failure only", ctx do
      ctx.configure.(scanner: Failing)
      file = upload!(ctx.org_id, "hello")
      log = capture_log(fn -> assert run(file) == {:error, :backend_down} end)
      refute log =~ "/secret/path"
      assert status(file) == :quarantined

      ctx.configure.(scanner: ClamAV, scanner_config: clamd({:limit, 1}))
      capture_log(fn -> assert run(file) == {:cancel, :too_large} end)
      assert status(file) == :quarantined
    end

    test "a file that is gone, was judged already or belongs to another organization is left alone", ctx do
      file = upload!(ctx.org_id, "hello")
      ctx.configure.(scanner: Noop)
      assert run(%{file | id: Ash.UUID.generate()}) == :ok
      assert run(%{file | org_id: Ash.UUID.generate()}) == :ok
      assert status(file) == :quarantined

      {:ok, _} = file |> Ash.Changeset.for_update(:mark_infected, %{}) |> Ash.update(authorize?: false)
      assert run(file) == :ok
      assert status(file) == :infected
    end

    test "SCANVERDICTBYNOBODY no person may say what the scan said, an admin neither", ctx do
      file = upload!(ctx.org_id, "hello")
      admin = %{id: Ash.UUID.generate(), org_id: ctx.org_id, role: :admin}
      for action <- [:promote, :mark_infected] do
        assert {:error, %Ash.Error.Forbidden{}} = file |> Ash.Changeset.for_update(action, %{}, actor: admin) |> Ash.update(actor: admin)
      end
      assert status(file) == :quarantined
    end
  end

  describe "the sweep" do
    test "SWEEPWAITING it enqueues the files that wait, each once, and nothing in an app without a scanner", ctx do
      [old, judged, fresh] = for _ <- 1..3, do: upload!(ctx.org_id, "hello")
      Enum.each([old, judged], &age(&1, 3_600))
      {:ok, _} = judged |> Ash.Changeset.for_update(:mark_infected, %{}) |> Ash.update(authorize?: false)

      assert ScanSweepWorker.perform(%Oban.Job{}) == :ok
      assert jobs() == []

      ctx.configure.(scanner: Noop)
      assert ScanSweepWorker.perform(%Oban.Job{}) == :ok
      assert ScanSweepWorker.perform(%Oban.Job{}) == :ok
      assert Enum.map(jobs(), & &1.args["file_id"]) == [old.id]
      refute fresh.id == old.id
    end

    test "SWEEPALL it goes on past its first batch", ctx do
      now = DateTime.utc_now()
      rows = for _ <- 1..501, do: upload!(ctx.org_id, "x")
      assert length(rows) == 501
      TestRepo.query!("UPDATE nef_file SET nef_inserted_at = $1", [DateTime.add(now, -3_600)])
      ctx.configure.(scanner: Noop)
      assert ScanSweepWorker.perform(%Oban.Job{}) == :ok
      assert length(jobs()) == 501
    end

    test "it is in the crontab, and its jobs have a queue" do
      assert {"*/15 * * * *", ScanSweepWorker} in Samen.Jobs.default_crontab()
      assert Samen.Jobs.default_queue_config()[:file_scans]
    end
  end

  test "SCANNERASKED whether the scanner works: it must clear a harmless file and report the test file", ctx do
    assert Files.check_scanner() == {:error, :no_scanner}
    refute Files.scanner_set_up?()

    ctx.configure.(scanner: ClamAV, scanner_config: clamd())
    assert Files.scanner_set_up?()
    capture_log(fn -> assert Files.check_scanner() == :ok end)

    ctx.configure.(scanner: Noop)
    assert Files.check_scanner() == {:error, :missed_the_test_file}

    ctx.configure.(scanner: ClamAV, scanner_config: clamd({:say, "stream: X FOUND\0"}))
    capture_log(fn -> assert Files.check_scanner() == {:error, :refused_a_harmless_file} end)

    ctx.configure.(scanner: ClamAV, scanner_config: %{address: "127.0.0.1:1"})
    assert Files.check_scanner() == {:error, :unreachable}
  end
end
