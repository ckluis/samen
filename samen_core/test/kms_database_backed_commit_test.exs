defmodule Samen.KmsDatabaseBackedCommitTest do
  @moduledoc """
  The managed key store and Postgres transactions (ADR-057), against a scratch database whose writes really commit: concurrent
  first writers end with one key, a rolled-back creation leaves none, a rolled-back erasure did not happen, and a transaction
  the database has aborted reads as "cannot tell".
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Samen.Kms.{Binding, DatabaseBacked}
  alias Samen.SchemaScratch, as: Scratch
  alias SamenCore.Support.FakeWrapper

  setup_all do
    Scratch.start_all!("kmscommit")
    Scratch.reset!(catalog?: false)
    Scratch.migrate(Scratch.Repo, Path.expand("../priv/test_repo/migrations", __DIR__))
    :ok
  end

  setup do
    start_supervised!({FakeWrapper, ["k1"]})
    before = for key <- [:vault_repo, :marketing_repo, :kms_wrapper], do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :vault_repo, repo())
    Application.put_env(:samen_core, :marketing_repo, repo())
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    # an empty store for each test
    repo().query!("DROP TABLE " <> Enum.join(Samen.Kms.StoreSchema.tables(), ", "))
    repo().query!("DROP FUNCTION kms_subject_key_guard_row(), kms_subject_key_refuse_truncate(), kms_subject_key_live_version(), kms_key_version_guard()")
    repo().query!("DELETE FROM samen_schema_version WHERE sch_component = 'samen_kms_store'")
    repo().query!("DELETE FROM kms_store_binding")
    repo().query!("DELETE FROM schema_migrations WHERE version IN (20261223120000, 20261224090000)")
    Scratch.migrate(repo(), Path.expand("../priv/test_repo/migrations", __DIR__))
    :ok
  end

  defp repo, do: Scratch.Repo
  defp subjects, do: repo().query!("SELECT kms_subject_id FROM kms_subject_key ORDER BY 1").rows |> List.flatten()

  test "concurrent first writers of one subject all get the one stored key, in a store that starts once" do
    answers =
      1..12
      |> Enum.map(fn _ -> Task.async(fn -> with {:ok, _} <- DatabaseBacked.generate_subject_key("a"), do: DatabaseBacked.unwrap("a") end) end)
      |> Task.await_many()

    assert [{:ok, <<_::256>>}] = Enum.uniq(answers)
    assert subjects() == ["a", "sys:store"]
  end

  test "a second writer waits for the first: it reads the key when the first commits, and makes its own when it does not" do
    {:ok, _} = DatabaseBacked.generate_subject_key("someone")

    for {outcome, subject} <- [{:commit, "a"}, {:rollback, "b"}] do
      test = self()

      first =
        Task.async(fn ->
          repo().transaction(fn ->
            {:ok, wrapped} = DatabaseBacked.generate_subject_key(subject)
            send(test, {:made, wrapped})
            receive do: (:go -> :ok)
            if outcome == :rollback, do: repo().rollback(:no)
          end)
        end)

      assert_receive {:made, wrapped}, 2_000
      second = Task.async(fn -> DatabaseBacked.generate_subject_key(subject) end)
      assert Task.yield(second, 200) == nil
      send(first.pid, :go)
      Task.await(first)

      assert {:ok, stored} = Task.await(second)
      assert outcome == :commit == (stored == wrapped)
      assert {:ok, ^stored} = DatabaseBacked.generate_subject_key(subject)
    end
  end

  test "a creation that is rolled back leaves no key, no store and no binding; the same creation committed leaves all three" do
    make = fn -> {Binding.guard_key_creation(repo(), adapter: DatabaseBacked), DatabaseBacked.generate_subject_key("a")} end

    assert {:error, {:ok, {:ok, _}}} = repo().transaction(fn -> repo().rollback(make.()) end)
    assert subjects() == []
    assert {:unbound, :empty} = Binding.state(repo(), adapter: DatabaseBacked, create?: false) |> unknown_is_empty()
    assert repo().query!("SELECT 1 FROM kms_key_version").num_rows == 0
    assert repo().query!("SELECT 1 FROM kms_store_binding").num_rows == 0

    assert {:ok, {:ok, {:ok, _}}} = repo().transaction(make)
    assert subjects() == ["a", "sys:store"]
    assert {:bound, _} = Binding.state(repo(), adapter: DatabaseBacked)
  end

  # a store that has made no key has no identity to compare yet
  defp unknown_is_empty({:unknown, :store_missing}), do: {:unbound, :empty}

  test "an erasure is final when its transaction commits, and did not happen when it rolls back" do
    {:ok, _} = DatabaseBacked.generate_subject_key("a")
    {:ok, dek} = DatabaseBacked.unwrap("a")

    repo().transaction(fn -> repo().rollback(DatabaseBacked.shred("a")) end)
    assert {:ok, ^dek} = DatabaseBacked.unwrap("a")

    assert {:ok, {:ok, %{state: :shredded}}} = repo().transaction(fn -> DatabaseBacked.shred("a") end)
    assert {:error, :shredded} = DatabaseBacked.unwrap("a")
  end

  test "in a transaction the database has aborted every answer is 'cannot tell', and outside it the key is there" do
    {:ok, _} = DatabaseBacked.generate_subject_key("a")

    repo().transaction(fn ->
      assert {:error, _} = repo().query("SELECT 1/0")
      assert {:error, :unavailable} = DatabaseBacked.unwrap("a")
      assert {:error, :unavailable} = DatabaseBacked.attest("a")
      assert {:error, :unavailable} = DatabaseBacked.shred("a")
      assert DatabaseBacked.key_material_present?("nobody")
      repo().rollback(:done)
    end)

    assert {:ok, _} = DatabaseBacked.unwrap("a")
    refute DatabaseBacked.key_material_present?("nobody")
  end
end
