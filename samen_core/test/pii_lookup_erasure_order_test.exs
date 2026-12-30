# MUTATION_OWNS: samen_core/lib/samen/pii/lookup.ex
defmodule Samen.Pii.LookupErasureOrderTest do
  @moduledoc """
  A change of a contact's address and the erasure of the contact run one after the other. Proven with two real connections: while the change is
  open the erasure waits for the contact's rows in the vault, and when it goes on it empties what the change wrote.

  The contact is committed and deleted on exit; nothing is erased in the key store.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Samen.Auth.BlindIndexErasure
  alias Samen.Pii.Lookup
  alias Samen.Vault.VaultRow
  alias SamenCore.Support.CrmScopeFixture.Person
  alias SamenCore.TestRepo, as: Repo

  setup do
    # the tasks below work on rows of an organization, as the page that starts one would have named (ADR-066)
    Samen.RowSecurity.put_across("a test")
    Samen.TestSandbox.auto!(Repo)
    org = Ash.UUID.generate()
    ada = Person |> Ash.Changeset.for_create(:create, %{org_id: org, display_name: "Ada", full_name: %{first: "Ada", last: "Contact"}, emails: emails("ada@example.test")}) |> Ash.create!(authorize?: false)

    on_exit(fn ->
      Repo.delete_all(from(l in Lookup, where: l.subject_id == ^ada.id))
      Repo.delete_all(from(p in Person, where: p.id == ^ada.id))
      Repo.delete_all(from(v in VaultRow, where: v.subject_id == ^ada.id))
    end)

    %{org: org, ada: ada}
  end

  defp emails(address), do: [%{label: "work", address: address}]
  defp find(org, address), do: Lookup.find(Person, :emails, org, address)

  # the change, stopped until it is told to go on: the contact is written and its fingerprints are not
  defp change(ada, address) do
    test = self()

    :telemetry.attach(
      "lookup-order",
      [:samen_core, :test_repo, :query],
      fn _event, _time, %{query: query}, _config ->
        if Process.get(:stops) && query =~ ~r/^UPDATE "scp_person"/ do
          Process.delete(:stops)
          send(test, {:stopped, self()})
          receive(do: (:commit -> :ok), after: (10_000 -> raise("nobody let it go on")))
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("lookup-order") end)

    task =
      Task.async(fn ->
        Process.put(:stops, true)
        Person |> Repo.get!(ada.id) |> Ash.Changeset.for_update(:update, %{emails: emails(address)}) |> Ash.update!(authorize?: false)
        :ok
      end)

    assert_receive {:stopped, pid} when pid == task.pid, 5_000
    task
  end

  # what an erasure does in the database, in its order: the vault, then the fingerprints
  defp erase(ada, wait) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '#{wait}ms'")
      Repo.update_all(from(v in VaultRow, where: v.subject_id == ^ada.id and v.state != "shredded"), set: [state: "shredded"])
      {:ok, %{specs: specs}} = BlindIndexErasure.plan(resources: [Person])
      BlindIndexErasure.erase_subject(ada.id, Repo, bidx_specs: specs)
    end)
  end

  test "an erasure that begins while a contact is changed waits, and then empties what the change wrote", %{org: org, ada: ada} do
    task = change(ada, "new@example.test")
    assert_raise Postgrex.Error, ~r/lock/, fn -> erase(ada, 150) end

    waiting = Task.async(fn -> erase(ada, 10_000) end)
    refute Task.yield(waiting, 200)
    send(task.pid, :commit)
    assert :ok = Task.await(task)
    # CONTROL: the change was made; it is the erasure after it that empties the row
    assert {:ok, _} = Task.await(waiting, 15_000)
    assert {find(org, "ada@example.test"), find(org, "new@example.test")} == {{:ok, []}, {:ok, []}}
    assert %{fingerprints: nil} = Repo.one(from(l in Lookup, where: l.subject_id == ^ada.id))
  end

  test "without an erasure the changed contact is found", %{org: org, ada: ada} do
    task = change(ada, "new@example.test")
    send(task.pid, :commit)
    Task.await(task)
    assert find(org, "new@example.test") == {:ok, [ada.id]}
  end
end
