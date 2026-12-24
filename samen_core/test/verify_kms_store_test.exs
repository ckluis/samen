defmodule Samen.Kms.StoreCheckTest do
  @moduledoc """
  `mix samen.verify.kms_store` (`Samen.Kms.StoreCheck`): each way the tables of the managed key store can stop being the
  framework's, or can be read past the store, is one finding; the tables as they are laid have none. DDL is transactional, so
  every defect is planted in the sandbox.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Verify.KmsStore
  alias Samen.Kms.StoreCheck
  alias SamenCore.TestRepo, as: Repo

  defmodule Reader do
    @moduledoc false
    use Ash.Resource, domain: nil, data_layer: AshPostgres.DataLayer

    postgres do
      table("kms_subject_key")
      repo(SamenCore.TestRepo)
    end

    attributes do
      attribute(:id, :string, primary_key?: true, allow_nil?: false, source: :kms_subject_id)
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
  end

  defp resources, do: Samen.Catalog.resource_modules(Application.get_env(:samen_core, :ash_domains, []))

  defp finding(sql, pattern) do
    assert StoreCheck.run(Repo, resources()) == []
    Repo.query!(sql)
    assert [line] = StoreCheck.run(Repo, resources())
    assert line =~ pattern
  end

  test "the tables as the migration lays them have no finding" do
    assert resources() != []
    assert KmsStore.check(Repo, resources()) == []
  end

  test "a trigger that is switched off is a finding" do
    finding("ALTER TABLE kms_subject_key DISABLE TRIGGER kms_subject_key_guard_row_tg", "kms_subject_key_guard_row_tg")
  end

  test "a check that was dropped is a finding" do
    finding("ALTER TABLE kms_subject_key DROP CONSTRAINT kms_subject_key_state", "kms_subject_key_state")
  end

  test "a rewrite rule is a finding" do
    finding("CREATE RULE keep AS ON UPDATE TO kms_subject_key DO INSTEAD NOTHING", "the rewrite rule keep")
  end

  test "a publication that carries a key table is a finding" do
    finding("CREATE PUBLICATION everything FOR TABLE kms_subject_key", "the publication everything")
  end

  test "a catalog row for a key table is a finding" do
    finding("INSERT INTO tam_table (tam_table_name, tam_resource) VALUES ('kms_subject_key', 'X')", "the catalog lists it")
  end

  test "a database without a catalog has the other checks" do
    Repo.query!("DROP TABLE tam_table CASCADE")
    finding("ALTER TABLE kms_subject_key DISABLE TRIGGER kms_subject_key_guard_row_tg", "kms_subject_key_guard_row_tg")
  end

  test "an Ash resource on a key table is a finding" do
    assert [line] = StoreCheck.run(Repo, [Reader | resources()])
    assert line =~ "kms_subject_key: the resource"
    assert line =~ "Reader"
  end

  test "a database without the store is said to be without it, and tables without a version row are a finding" do
    finding("DELETE FROM samen_schema_version WHERE sch_component = 'samen_kms_store'", "has no row for samen_kms_store")

    Repo.query!("DROP TABLE " <> Enum.join(Samen.Kms.StoreSchema.tables(), ", "))
    assert StoreCheck.run(Repo, resources()) == :not_installed
    assert ExUnit.CaptureIO.capture_io(fn -> assert KmsStore.check(Repo, resources()) == [] end) =~ "not installed"
  end
end
