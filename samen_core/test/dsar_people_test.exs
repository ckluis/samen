defmodule Samen.Dsar.PeopleTest do
  @moduledoc """
  Finding the record an export or an erasure is about: which kinds are listed, that only the organisation's records are, that
  names follow the reader's plane, and that a search goes on where it stopped. `Samen.Dsar.contents/2` says what an export
  would hold, without a value.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  alias Samen.Dsar
  alias Samen.Dsar.People
  alias SamenCore.Support.{Archivable, Clinical, CrmScopeFixture}
  alias SamenCore.TestRepo, as: Repo

  @person Archivable.Person
  @tenant %{plane: :tenant}
  @operator %{id: "op-1", plane: :operator}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    org = Ecto.UUID.generate()
    %{org: org, tenant: Map.put(@tenant, :org_id, org)}
  end

  defp person(org, first, last \\ "Anders") do
    @person
    |> Ash.Changeset.for_create(:create, %{org_id: org, emails: [%{address: "#{String.downcase(first)}@example.test"}], full_name: %{first: first, last: last}})
    |> Ash.create!(authorize?: false)
  end

  defp page(org, actor, opts \\ []), do: People.page(@person, org, actor, [repo: Repo] ++ opts)
  defp search(org, actor, text, opts \\ []), do: People.search(@person, org, actor, text, [repo: Repo] ++ opts)

  test "a kind is a record of an organisation with a name or an address, and not a message" do
    kinds = People.kinds([Archivable, CrmScopeFixture, Clinical, Samen.AI.Domain])
    assert Archivable.Person in kinds
    assert CrmScopeFixture.Person in kinds
    refute Archivable.Widget in kinds
    refute Samen.AI.Agent.Run in kinds

    # an address counts, an address beside a message body does not, and neither does a record with a street or a text
    alias SamenCore.Support.{AutomationFixture, DocsFixture, LocationsFixture, MailboxFixture}
    found = People.kinds([MailboxFixture, AutomationFixture, LocationsFixture, DocsFixture])
    assert Enum.sort(found) == [AutomationFixture.Subject, AutomationFixture.Target, MailboxFixture.Connection]
  end

  test "a name is a field of the vault of names or of the type of a name, and nothing else" do
    assert kind?("pii_attribute :nickname, :string, vault: :pii_name", "pii_name")
    assert kind?("pii_attribute :signed_by, Samen.Type.FullName, vault: :pii_note", "pii_note")
    refute kind?("pii_attribute :note, :string, vault: :pii_note", "pii_note")
  end

  @subject SamenCore.Support.VaultDerivedFixture.Subject

  # Is a throwaway resource that declares `field` a kind? It has the registered abbrev of the fixture it stands in for, and is gone after.
  defp kind?(field, vault) do
    Code.compile_string("""
    defmodule #{inspect(@subject)} do
      use Samen.Resource, otp_app: :samen_core, domain: nil, validate_domain_inclusion?: false, data_layer: AshPostgres.DataLayer, abbrev: "vdu"

      postgres do
        table "vdu_subject"
        repo SamenCore.TestRepo
      end

      pii do
        vault :#{vault}
        #{field}
      end
    end

    defmodule #{inspect(__MODULE__)}.Kinds do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource #{inspect(@subject)}
      end
    end
    """)

    People.kinds([Module.concat(__MODULE__, Kinds)]) == [@subject]
  after
    for module <- [@subject, Module.concat(Inspect, @subject), Module.concat(__MODULE__, Kinds)] do
      :code.purge(module)
      :code.delete(module)
    end
  end

  test "a page lists the organisation's records, archived ones marked, and no other organisation's", %{org: org, tenant: tenant} do
    alice = person(org, "Alice")
    gone = person(org, "Gone")
    Ash.destroy!(gone, authorize?: false)
    stranger = person(Ecto.UUID.generate(), "Stranger")

    %{rows: rows, next: nil} = page(org, tenant)
    assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort([alice.id, gone.id])
    assert %{archived_at: %DateTime{}} = Enum.find(rows, &(&1.id == gone.id))
    assert %{archived_at: nil} = Enum.find(rows, &(&1.id == alice.id))

    assert %{id: id} = People.find(gone.id, org, tenant, repo: Repo, domains: [Archivable])
    assert id == gone.id
    assert People.find(stranger.id, org, tenant, repo: Repo, domains: [Archivable]) == nil
    assert People.find("no-id", org, tenant, repo: Repo, domains: [Archivable]) == nil

    # a record without protected fields is about nobody
    widget = Archivable.Widget |> Ash.Changeset.for_create(:create, %{org_id: org, name: "W", code: "w"}) |> Ash.create!(authorize?: false)
    assert People.find(widget.id, org, tenant, repo: Repo, domains: [Archivable]) == nil
  end

  test "pages follow each other, and a cursor that is no id is the first page", %{org: org, tenant: tenant} do
    ids = for n <- 1..51, do: person(org, "P#{n}").id
    first = page(org, tenant)
    second = page(org, tenant, after: first.next)
    assert length(first.rows) == 50 and length(second.rows) == 1 and second.next == nil
    assert Enum.sort(Enum.map(first.rows ++ second.rows, & &1.id)) == Enum.sort(ids)
    assert page(org, tenant, after: "x") == first

    # a page that is exactly full is the last one
    Repo.query!("DELETE FROM avf_person WHERE avf_id = $1", [Ecto.UUID.dump!(hd(second.rows).id)])
    assert %{rows: rows, next: nil} = page(org, tenant)
    assert length(rows) == 50
  end

  test "GREEN: the organisation reads names in clear; RED: an operator without a grant reads none, and finds none", %{org: org, tenant: tenant} do
    person(org, "Alice")
    [clear] = page(org, tenant).rows
    assert inspect(clear.name) =~ "Alice"
    [masked] = page(org, @operator).rows
    for value <- [masked.name, masked.address], do: assert(match?(%Samen.Masked{}, value) or match?(%Ash.ForbiddenField{}, value))
    refute inspect(masked) =~ "Alice"

    assert [_] = search(org, tenant, "alice").rows
    assert search(org, @operator, "alice").rows == []
    assert search(org, @operator, "•").rows == []
  end

  test "a search finds part of a name or an address, whatever its case, and nothing for no text", %{org: org, tenant: tenant} do
    alice = person(org, "Alice")
    person(org, "Bob", "Berg")
    for text <- ["ALICE", "alice  anders", "ice@exa", " anders "], do: assert(Enum.map(search(org, tenant, text).rows, & &1.id) == [alice.id])
    assert search(org, tenant, "carol").rows == []
    assert %{rows: [], scanned: 2, next: nil} = search(org, tenant, "  ")
  end

  test "a search opens a bounded number of records and says where it stopped", %{org: org, tenant: tenant} do
    blank = fn n -> Repo.insert_all("avf_person", for(_ <- 1..n, do: blank(org))) end
    blank.(People.scan_size())
    assert %{rows: [], scanned: 500, next: nil} = search(org, tenant, "alice")
    blank.(1)
    assert %{scanned: 500, next: next} = search(org, tenant, "alice")
    assert is_binary(next)
    assert %{scanned: 1, next: nil} = search(org, tenant, "alice", after: next)
  end

  defp blank(org) do
    now = DateTime.utc_now(:second)
    %{avf_id: Ecto.UUID.bingenerate(), avf_org_id: Ecto.UUID.dump!(org), avf_inserted_at: now, avf_updated_at: now}
  end

  test "the contents of an export name every field and hold no value", %{org: org} do
    alice = person(org, "Alice")
    opts = [repo: Repo, org_id: org, domains: [Archivable]]
    assert {:ok, contents} = Dsar.contents(alice.id, opts)
    assert {:ok, bundle} = Dsar.export_subject(alice.id, [plane: :tenant] ++ opts)

    assert contents.personal_data == Enum.map(bundle.personal_data, &Map.delete(&1, :value))
    assert contents.personal_data != []
    assert Map.take(contents, [:withheld, :not_included, :records, :organization]) == Map.take(bundle, [:withheld, :not_included, :records, :organization])
    refute inspect(contents) =~ "alice"
    refute_vault_token(inspect(contents))

    assert {:error, :subject_not_in_org} = Dsar.contents(alice.id, Keyword.put(opts, :org_id, Ecto.UUID.generate()))
    assert {:error, :org_id_required} = Dsar.contents(alice.id, Keyword.delete(opts, :org_id))
  end

  test "looking at the contents is not recorded as an export; the export is", %{org: org} do
    alice = person(org, "Alice")
    assert {:ok, _} = Dsar.contents(alice.id, repo: Repo, org_id: org, domains: [Archivable])
    refute alice.id in Dsar.affected_subjects(repo: Repo, org_id: org)
    assert {:ok, _} = Dsar.export_subject(alice.id, repo: Repo, org_id: org, domains: [Archivable])
    assert alice.id in Dsar.affected_subjects(repo: Repo, org_id: org)
  end
end
