defmodule Samen.Erasure.RequestLockTest do
  @moduledoc """
  Two requests for the erasure of one record are decided one after the other, so that they make one job. Proven with two
  real connections: while another one holds the lock of this record a request waits. Nothing is committed.
  """
  use ExUnit.Case, async: false

  alias Samen.Erasure.Requests
  alias SamenCore.Support.Archivable
  alias SamenCore.TestRepo, as: Repo

  setup do: Samen.TestSandbox.auto!(Repo)

  defp hold(subject_id) do
    test = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["samen:erasure_request:" <> subject_id])
          send(test, :held)
          receive(do: (:release -> :ok), after: (10_000 -> :ok))
        end)
      end)

    assert_receive :held, 5_000
    task
  end

  defp ask(subject_id) do
    fn ->
      {:error, answer} =
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL lock_timeout = '150ms'")
          Repo.rollback(Requests.request(subject_id, Ecto.UUID.generate(), "admin-1", repo: Repo, domains: [Archivable]))
        end)

      answer
    end
    |> Task.async()
    |> Task.await()
  end

  test "a request waits for the one that is being decided for the same record, and for no other" do
    id = Ecto.UUID.generate()
    holder = hold(id)
    assert {:error, {:not_recorded, %Postgrex.Error{postgres: %{code: :lock_not_available}}}} = ask(id)
    assert {:error, :not_found} = ask(Ecto.UUID.generate())
    send(holder.pid, :release)
    Task.await(holder)
    assert {:error, :not_found} = ask(id)
  end
end
