# MUTATION_OWNS: samen_core/lib/samen/vault/change.ex
defmodule Samen.Pii.LookupTest do
  @moduledoc """
  A contact is found by an address without decrypting any (`Samen.Pii.Lookup`): whichever action wrote it, in its own organization only, and
  only once every contact of the organization was looked at.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Samen.Auth.{BlindIndex, BlindIndexErasure}
  alias Samen.Pii.Lookup
  alias Samen.Pii.Lookup.Backfill
  alias SamenCore.Support.{CrmScopeFixture, SkeletonKms}
  alias SamenCore.Support.CrmScopeFixture.Person
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    domains = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, domains ++ [CrmScopeFixture])

    on_exit(fn ->
      Application.put_env(:samen_core, :host_domains, domains)
      Application.delete_env(:samen_core, :kms_adapter)
    end)

    %{org: Ash.UUID.generate()}
  end

  defp emails(addresses), do: for(address <- addresses, do: %{label: "work", address: address})
  defp attrs(org, addresses), do: %{org_id: org, display_name: "Ada", full_name: %{first: "Ada", last: "Contact"}, emails: emails(addresses)}
  defp contact!(org, addresses), do: Person |> Ash.Changeset.for_create(:create, attrs(org, addresses)) |> Ash.create!(authorize?: false)
  defp update!(person, attrs), do: person |> Ash.Changeset.for_update(:update, attrs) |> Ash.update!(authorize?: false)
  defp find(org, address), do: Lookup.find(Person, :emails, org, address)
  defp row(person), do: Repo.one(from(l in Lookup, where: l.subject_id == ^person.id))
  # as the release before left it
  defp unseen!(person), do: Repo.delete_all(from(l in Lookup, where: l.subject_id == ^person.id))
  defp backfill(page \\ 200), do: Backfill.run([Person], page)
  defp outage, do: Application.put_env(:samen_core, :kms_adapter, SkeletonKms)

  describe "a contact is found" do
    test "by each of its addresses however it is written, and by no other, nor in another organization", %{org: org} do
      ada = contact!(org, ["Ada@Example.test", "second@example.test"])
      bea = contact!(org, ["bea@example.test"])
      other = Ash.UUID.generate()
      twin = contact!(other, ["ada@example.test"])

      assert find(org, " ada@EXAMPLE.test ") == {:ok, [ada.id]}
      assert find(org, "second@example.test") == {:ok, [ada.id]}
      assert find(org, "bea@example.test") == {:ok, [bea.id]}
      assert find(other, "ada@example.test") == {:ok, [twin.id]}
      for nobody <- ["example.test", "da@example.test", "", nil, <<255>>], do: assert(find(org, nobody) == {:ok, []})
    end

    test "with everybody who has the address", %{org: org} do
      ids = for _ <- 1..3, do: contact!(org, ["info@example.test"]).id
      assert {:ok, found} = find(org, "info@example.test")
      assert Enum.sort(found) == Enum.sort(ids)
      assert Lookup.shared(Person, :emails, org) == 1
      assert length(Lookup.sharing(Person, :emails, org, hd(ids), 5)) == 2
      assert length(Lookup.sharing(Person, :emails, org, hd(ids), 1)) == 1
      refute hd(ids) in Lookup.sharing(Person, :emails, org, hd(ids), 5)
    end

    test "by what it has now: changed, cleared, set again, or untouched by another change", %{org: org} do
      ada = contact!(org, ["ada@example.test"])
      ada = update!(ada, %{job_title: "Captain"})
      assert find(org, "ada@example.test") == {:ok, [ada.id]}

      ada = update!(ada, %{emails: emails(["new@example.test"])})
      assert {find(org, "ada@example.test"), find(org, "new@example.test")} == {{:ok, []}, {:ok, [ada.id]}}

      # Ash takes nil for "no change" on a record that was read without the field
      ada = update!(Repo.get!(Person, ada.id), %{emails: nil})
      assert find(org, "new@example.test") == {:ok, []}
      assert %{fingerprints: nil} = row(ada)
      assert Lookup.ready?(Person, :emails, org)

      update!(ada, %{emails: emails(["new@example.test"])})
      assert find(org, "new@example.test") == {:ok, [ada.id]}
    end

    test "by the address of an earlier token that is set again", %{org: org} do
      ada = contact!(org, ["ada@example.test"])
      %{emails: %Samen.Masked{} = earlier} = Repo.get!(Person, ada.id)
      ada = update!(ada, %{emails: emails(["new@example.test"])})
      ada = update!(ada, %{emails: earlier})
      assert {find(org, "ada@example.test"), find(org, "new@example.test")} == {{:ok, [ada.id]}, {:ok, []}}
    end

    test "after a bulk create, and one without an address holds none", %{org: org} do
      inputs = for n <- 1..3, do: attrs(org, ["bulk-#{n}@example.test"])
      assert %{status: :success} = Ash.bulk_create(inputs ++ [Map.delete(attrs(org, []), :emails)], Person, :create, authorize?: false, return_errors?: true)
      assert {:ok, [_]} = find(org, "bulk-3@example.test")
      assert Lookup.ready?(Person, :emails, org)
    end
  end

  test "what is stored is no address, and no hash another purpose or another organization has", %{org: org} do
    other = Ash.UUID.generate()
    [one, two] = for org <- [org, other], do: org |> contact!(["ada@example.test"]) |> row() |> Map.fetch!(:fingerprints) |> hd()
    {:ok, sign_in} = BlindIndex.compute("ada@example.test")
    {:ok, stopped} = BlindIndex.derived_key("samen.marketing.stopped_address.v1")
    stopped = Base.encode16(:crypto.mac(:hmac, :sha256, stopped, [Ecto.UUID.dump!(org), "ada@example.test"]))
    plain = Base.encode16(:crypto.hash(:sha256, "ada@example.test"))
    assert length(Enum.uniq([one, two, sign_in, stopped, plain])) == 5
    assert one =~ ~r/\A[0-9A-F]{64}\z/
    %{rows: rows} = Repo.query!("SELECT to_jsonb(l)::text FROM pii_lookup l")
    refute inspect(rows) =~ "example"
  end

  test "a contact in the archive keeps its row and is not counted as sharing; one deleted for good takes it along", %{org: org} do
    [ada, bea] = for _ <- 1..2, do: contact!(org, ["ada@example.test"])
    assert Lookup.shared(Person, :emails, org) == 1

    Ash.destroy!(ada, authorize?: false)
    assert %{fingerprints: [_]} = row(ada)
    assert Lookup.shared(Person, :emails, org) == 0
    assert Lookup.sharing(Person, :emails, org, bea.id, 5) == []

    Ash.destroy!(bea, action: :destroy_permanently, authorize?: false)
    assert row(bea) == nil
    # CONTROL: the other one's is still there
    assert row(ada)
  end

  test "an erasure empties the row, and the organization stays ready", %{org: org} do
    ada = contact!(org, ["ada@example.test"])
    bea = contact!(org, ["ada@example.test"])
    {:ok, %{specs: specs}} = BlindIndexErasure.plan(resources: [Person])
    assert %{"rows_tombstoned" => 1} = ada.id |> BlindIndexErasure.erase_subject(Repo, bidx_specs: specs) |> Enum.find(&(&1["resource"] == "Pii.Lookup"))
    assert find(org, "ada@example.test") == {:ok, [bea.id]}
    assert %{fingerprints: nil} = row(ada)
    assert Lookup.ready?(Person, :emails, org)
  end

  test "a lost key is not replaced while a fingerprint is stored, and an empty row is none", %{org: org} do
    contact!(org, [])
    assert BlindIndex.indexed_values(resources: [Person]) == :none
    contact!(org, ["ada@example.test"])
    assert BlindIndex.indexed_values(resources: [Person]) == :values
  end

  test "a contact is not written while its fingerprints cannot be made", %{org: org} do
    contact!(org, ["ada@example.test"])

    defmodule NoSystemKey do
      @behaviour Samen.Kms
      @real Samen.Kms.adapter()
      @system Samen.Auth.BlindIndex.bidx_subject()
      def attest(@system), do: {:error, :down}
      def attest(id), do: @real.attest(id)
      def unwrap(@system), do: {:error, :down}
      def unwrap(id), do: @real.unwrap(id)
      defdelegate generate_subject_key(id), to: @real
      defdelegate shred(id), to: @real
      defdelegate key_material_present?(id), to: @real
      defdelegate backups_disabled?, to: @real
      defdelegate pseudonym(id, target), to: @real
      defdelegate list_active_subjects, to: @real
    end

    Application.put_env(:samen_core, :kms_adapter, NoSystemKey)

    capture_log(fn ->
      assert {:error, error} = Person |> Ash.Changeset.for_create(:create, attrs(org, ["bea@example.test"])) |> Ash.create(authorize?: false)
      assert Exception.message(error) =~ "fingerprints"
      refute Exception.message(error) =~ "bea@"
      assert find(org, "ada@example.test") == {:error, :unavailable}
    end)

    assert Repo.aggregate(from(p in Person, where: p.org_id == ^org), :count) == 1
  end

  describe "a contact nobody looked at" do
    test "makes the organization not ready, and no other", %{org: org} do
      other = Ash.UUID.generate()
      ada = contact!(org, ["ada@example.test"])
      contact!(org, ["bea@example.test"])
      contact!(other, ["ada@example.test"])
      unseen!(ada)

      assert find(org, "bea@example.test") == {:error, :not_ready}
      assert Lookup.missing(Person, :emails, org) == 1
      assert {:ok, [_]} = find(other, "ada@example.test")

      assert %{recorded: 3, unfinished: 0, changed: 0} = backfill()
      assert find(org, "ada@example.test") == {:ok, [ada.id]}
    end

    test "is looked at by the backfill at every border of a page, and a second run changes nothing", %{org: org} do
      people = for n <- 1..5, do: contact!(org, ["c#{n}@example.test"])

      for page <- [1, 2, 5, 6] do
        Enum.each(people, &unseen!/1)
        assert {page, backfill(page)} == {page, %{recorded: 5, unfinished: 0, changed: 0}}
        for {person, n} <- Enum.with_index(people, 1), do: assert(find(org, "c#{n}@example.test") == {:ok, [person.id]})
      end

      rows = fn -> Repo.all(from(l in Lookup, order_by: l.subject_id, select: {l.subject_id, l.fingerprints})) end
      before = rows.()
      assert %{recorded: 5} = backfill()
      assert rows.() == before
    end

    test "whose address cannot be read is counted and stays not ready; one that was erased holds none", %{org: org} do
      ada = contact!(org, ["ada@example.test"])
      unseen!(ada)
      outage()
      capture_log(fn -> assert backfill() == %{recorded: 0, unfinished: 1, changed: 0} end)
      Application.delete_env(:samen_core, :kms_adapter)
      refute Lookup.ready?(Person, :emails, org)

      Repo.query!("UPDATE pii_vault SET state = 'shredded' WHERE subject_id = $1", [ada.id])
      assert backfill() == %{recorded: 1, unfinished: 0, changed: 0}
      assert %{fingerprints: nil} = row(ada)
      assert Lookup.ready?(Person, :emails, org)
    end

    test "and that is changed while the backfill reads it keeps what the app wrote", %{org: org} do
      ada = contact!(org, ["ada@example.test"])
      unseen!(ada)
      test = self()

      # between the read and the write of the page: the first statement that locks
      :telemetry.attach(
        "lookup-race",
        [:samen_core, :test_repo, :query],
        fn _event, _time, %{query: query}, _config ->
          if self() == test and query =~ ~s(FROM "pii_vault") and Process.get(:raced) == nil do
            Process.put(:raced, true)
            update!(ada, %{emails: emails(["new@example.test"])})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("lookup-race") end)
      assert backfill() == %{recorded: 0, unfinished: 0, changed: 1}
      assert Process.get(:raced)
      assert {find(org, "ada@example.test"), find(org, "new@example.test")} == {{:ok, []}, {:ok, [ada.id]}}
    end
  end

  describe "a contact that is erased while the backfill reads it" do
    # `fun` runs between the read of the page and the transaction that writes its rows
    defp backfill_after(ada, fun) do
      test = self()
      Process.delete(:raced)

      :telemetry.attach(
        "lookup-erased",
        [:samen_core, :test_repo, :query],
        fn _event, _time, %{query: query}, _config ->
          if self() == test and query =~ ~s(FROM "pii_vault") and Process.get(:raced) == nil do
            Process.put(:raced, true)
            fun.()
          end
        end,
        nil
      )

      unseen!(ada)
      result = backfill()
      :telemetry.detach("lookup-erased")
      assert Process.get(:raced)
      result
    end

    test "is found by nothing afterwards, and the organization is ready", %{org: org} do
      ada = contact!(org, ["ada@example.test"])

      # CONTROL: the same moment without an erasure
      assert %{recorded: 1} = backfill_after(ada, fn -> :ok end)
      assert find(org, "ada@example.test") == {:ok, [ada.id]}

      assert %{recorded: 1} = backfill_after(ada, fn -> Repo.update_all(from(v in Samen.Vault.VaultRow, where: v.subject_id == ^ada.id), set: [state: "shredded"]) end)
      assert find(org, "ada@example.test") == {:ok, []}
      assert %{fingerprints: nil} = row(ada)
      assert Lookup.ready?(Person, :emails, org)
    end
  end

  describe "a contact that is erased while it is changed" do
    # `fun` runs when the new address is in the vault and the contact is not written yet; answers the statements of the change
    defp update_during(ada, address, fun) do
      test = self()
      Process.delete(:raced)

      :telemetry.attach(
        "lookup-update",
        [:samen_core, :test_repo, :query],
        fn _event, _time, %{query: query}, _config ->
          if self() == test, do: send(test, {:query, query})

          if self() == test and query =~ ~s(INSERT INTO "pii_vault") and Process.get(:raced) == nil do
            Process.put(:raced, true)
            fun.()
          end
        end,
        nil
      )

      # with its organization, so that the fingerprints are made before the contact is written
      Person |> Repo.get!(ada.id) |> update!(%{emails: emails([address])})
      :telemetry.detach("lookup-update")
      assert Process.get(:raced)
      Stream.repeatedly(fn -> receive(do: ({:query, query} -> query), after: (0 -> nil)) end) |> Enum.take_while(& &1)
    end

    test "is found by no address the change wrote, and the organization is ready", %{org: org} do
      ada = contact!(org, ["ada@example.test"])

      # CONTROL: the same moment without an erasure
      update_during(ada, "new@example.test", fn -> :ok end)
      assert find(org, "new@example.test") == {:ok, [ada.id]}

      update_during(ada, "newer@example.test", fn -> Repo.update_all(from(v in Samen.Vault.VaultRow, where: v.subject_id == ^ada.id), set: [state: "shredded"]) end)
      assert {find(org, "new@example.test"), find(org, "newer@example.test")} == {{:ok, []}, {:ok, []}}
      assert %{fingerprints: nil} = row(ada)
      assert Lookup.ready?(Person, :emails, org)
    end

    test "is held in the vault before the contact is written, as an erasure takes them", %{org: org} do
      statements = org |> contact!(["ada@example.test"]) |> update_during("new@example.test", fn -> :ok end)
      held = Enum.find_index(statements, &(&1 =~ ~s(FROM "pii_vault") and &1 =~ "FOR SHARE"))
      written = Enum.find_index(statements, &(&1 =~ ~r/^UPDATE "scp_person"/))
      assert is_integer(held) and is_integer(written) and held < written, inspect(statements)
    end

    test "is not held for a change of something else, nor when it is made", %{org: org} do
      test = self()
      :telemetry.attach("lookup-held", [:samen_core, :test_repo, :query], fn _e, _t, %{query: query}, _c -> if(self() == test and query =~ "FOR SHARE", do: send(test, :held)) end, nil)
      on_exit(fn -> :telemetry.detach("lookup-held") end)
      ada = contact!(org, ["ada@example.test"])
      ada = update!(ada, %{job_title: "Captain"})
      refute_received :held
      # CONTROL
      update!(ada, %{emails: emails(["new@example.test"])})
      assert_received :held
    end
  end

  test "it asks one statement whether everybody was looked at, and one for the address, however many contacts there are", %{org: org} do
    for n <- 1..30, do: contact!(org, ["c#{n}@example.test"])
    test = self()
    :telemetry.attach("lookup-count", [:samen_core, :test_repo, :query], fn _e, _t, %{query: query}, _c -> if(self() == test, do: send(test, {:query, query})) end, nil)
    on_exit(fn -> :telemetry.detach("lookup-count") end)
    assert {:ok, [_]} = find(org, "c30@example.test")
    assert_received {:query, one}
    assert_received {:query, two}
    refute_received {:query, _}
    refute one <> two =~ "pii_vault"
  end

  test "asking for a field the resource is not found by is refused, and says what to declare", %{org: org} do
    assert_raise ArgumentError, ~r/declare `lookup :phones/, fn -> Lookup.find(Person, :phones, org, "1") end
  end
end
