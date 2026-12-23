defmodule Samen.KmsErasureListExportTest do
  @moduledoc """
  The scheduled copy of the erasure list to a place outside the database: off until it is configured, and never reported as done
  when nothing was stored.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/erasure_list/export_worker.ex
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Samen.Files.Storage
  alias Samen.Jobs
  alias Samen.Kms.ErasureList
  alias Samen.Kms.ErasureList.ExportWorker
  alias SamenCore.TestRepo, as: Repo

  @key :kms_erasure_list_export

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    root = Path.join(Mix.Project.build_path(), "erasure_export_#{System.unique_integer([:positive])}")

    on_exit(fn ->
      Application.delete_env(:samen_core, @key)
      File.rm_rf!(root)
    end)

    {:ok, root: root}
  end

  defp run(at \\ ~U[2026-12-23 14:17:00.000000Z]), do: ExportWorker.perform(%Oban.Job{scheduled_at: at})
  defp scheduled, do: for({_when, ExportWorker} = entry <- Jobs.default_crontab(), do: entry)

  test "nothing is scheduled and nothing is written until a place is configured", %{root: root} do
    assert scheduled() == []
    assert {:cancel, :not_configured} = run()

    Application.put_env(:samen_core, @key, storage: {Storage.Local, %{root: root}})
    assert [{"17 * * * *", ExportWorker}] = scheduled()
    assert :ok = run()
    assert File.exists?(root)

    Application.put_env(:samen_core, @key, storage: {Storage.Local, %{root: root}}, cron: "*/5 * * * *")
    assert [{"*/5 * * * *", ExportWorker}] = scheduled()
  end

  test "what it writes is a list kms.after_restore reads, one file per run", %{root: root} do
    Application.put_env(:samen_core, @key, storage: {Storage.Local, %{root: root}})
    {:ok, _} = Samen.Vault.store_field("someone", :pii_name, :name, "Ada", Repo)
    {:ok, _} = Samen.Erasure.shred("someone", repo: Repo)
    {:ok, on_record} = ErasureList.read_database(Repo)
    assert "someone" in Enum.map(on_record.entries, & &1.subject_id)

    assert :ok = run()
    assert :ok = run(~U[2026-12-23 15:17:00.000000Z])
    assert ["samen-erasures-20261223T141700Z.txt", "samen-erasures-20261223T151700Z.txt"] = root |> File.ls!() |> Enum.sort()
    assert {:ok, ^on_record} = ErasureList.read_file(Path.join(root, "samen-erasures-20261223T141700Z.txt"))
    refute File.read!(Path.join(root, "samen-erasures-20261223T141700Z.txt")) =~ "Ada"
  end

  test "a place that stores nothing fails the job", %{root: root} do
    # the storage says that it is not set up
    Application.put_env(:samen_core, @key, storage: {Storage.S3, %{}})
    assert {:error, :not_configured} = run()

    File.write!(root, "a file where the folder should be")
    Application.put_env(:samen_core, @key, storage: {Storage.Local, %{root: root}})
    assert {:error, reason} = run()
    assert reason in [:eexist, :enotdir]

    # a setting without a place is no place
    Application.put_env(:samen_core, @key, cron: "* * * * *")
    assert scheduled() == []
    assert {:cancel, :not_configured} = run()
  end
end
