defmodule Samen.DsarCompletenessTest do
  @moduledoc """
  A subject export is never silently incomplete, and it is bound to the organisation that owns the record.

  The record is looked up in the registered domains by its primary key (the vault subject). That lookup decides the
  organisation check, names the archived state and tells a current value from an earlier one. What the export withholds
  (sign-in secrets) or does not hold at all (clear columns, files, custom fields, other records) is named in the bundle.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  alias Samen.Dsar
  alias SamenCore.Support.{Archivable, CrmScopeFixture}
  alias SamenCore.TestRepo, as: Repo

  @domains [CrmScopeFixture, Archivable]
  @email "alice@example.test"
  @newer "alice.anders@example.test"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Samen.Kms.FileBacked.simulate_outage(false)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    on_exit(fn -> Samen.Kms.FileBacked.simulate_outage(false) end)
    %{org: Ecto.UUID.generate()}
  end

  defp person(org, attrs \\ %{}) do
    Archivable.Person
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{org_id: org, emails: %{"primary" => @email}, full_name: %{"first" => "Alice", "last" => "Anders"}}, attrs)
    )
    |> Ash.create!(authorize?: false)
  end

  defp export(id, org, opts \\ []) do
    Dsar.export_subject(id, Keyword.merge([repo: Repo, plane: :tenant, org_id: org, domains: @domains], opts))
  end

  defp export!(id, org, opts \\ []) do
    assert {:ok, bundle} = export(id, org, opts)
    bundle
  end

  defp entries(bundle, field), do: Enum.filter(bundle.personal_data, &(&1.field == field))

  describe "the organisation that owns the record" do
    test "RED: a record of another organisation is refused on every plane; CONTROL: its own organisation reads it in clear", %{org: org} do
      p = person(org)
      other = Ecto.UUID.generate()

      assert {:error, :subject_not_in_org} = export(p.id, other)
      assert {:error, :subject_not_in_org} = export(p.id, other, plane: :operator)
      # a refusal hands nothing over, so nothing is recorded as handed over
      refute p.id in Dsar.affected_subjects(repo: Repo)

      assert [%{value: value}] = entries(export!(p.id, org), "emails")
      assert value =~ @email
    end
  end

  describe "earlier values" do
    test "a value written before the current one is marked as earlier", %{org: org} do
      p = person(org)

      p
      |> Ash.Changeset.for_update(:update, %{emails: %{"primary" => @newer}})
      |> Ash.update!(authorize?: false)

      by_current = export!(p.id, org) |> entries("emails") |> Map.new(&{&1.current, &1.value})
      assert map_size(by_current) == 2
      assert by_current[true] =~ @newer
      assert by_current[false] =~ @email
    end
  end

  describe "archived records" do
    test "an archived record is exported and says when it was archived; a live one says nil", %{org: org} do
      p = person(org)
      assert [%{archived_at: nil}] = export!(p.id, org).records

      {:ok, _} = Samen.Archival.archive(p, authorize?: false)

      bundle = export!(p.id, org)
      assert [%{resource: "SamenCore.Support.Archivable.Person", archived_at: %DateTime{}, org_id: ^org}] = bundle.records
      assert [%{value: value}] = entries(bundle, "emails")
      assert value =~ @email
    end
  end

  describe "a value that cannot be read now" do
    test "RED: an outage of the key store is shown as unreadable, never as shredded; CONTROL: a shredded key is shredded", %{org: org} do
      p = person(org)
      Samen.Kms.FileBacked.simulate_outage(true)
      assert Enum.map(export!(p.id, org).personal_data, & &1.value) |> Enum.uniq() == ["[unreadable]"]

      Samen.Kms.FileBacked.simulate_outage(false)
      {:ok, _} = Samen.Kms.shred(p.id)
      assert Enum.map(export!(p.id, org).personal_data, & &1.value) |> Enum.uniq() == ["[shredded]"]
    end
  end

  describe "an organisation that cannot be established" do
    test "RED: with no record of this id the tenant plane reads nothing in clear and the bundle says what was not checked", %{org: org} do
      id = Ecto.UUID.generate()
      {:ok, _} = Samen.Vault.store_field(id, :pii_email, :emails, @email, Repo)

      bundle = export!(id, org)
      assert %{checked: false, reason: :no_record, note: "Not checked: " <> _} = bundle.organization
      assert bundle.records == []
      assert [%{value: value, current: nil}] = bundle.personal_data
      assert value == mask()
      refute inspect(bundle) =~ @email

      # CONTROL: the same export of a record that exists and names the organisation is in clear
      p = person(org)
      bundle = export!(p.id, org)
      assert %{checked: true, reason: nil} = bundle.organization
      assert inspect(bundle.personal_data) =~ @email
    end

    test "RED: with no registered resources the tenant plane reads nothing in clear, and the list says it cannot be complete", %{org: org} do
      p = person(org)
      bundle = export!(p.id, org, domains: [])

      assert %{checked: false, reason: :no_registered_resources} = bundle.organization
      assert Enum.all?(bundle.personal_data, &(&1.value == mask()))
      refute inspect(bundle) =~ @email
      assert :unknown_resources in Enum.map(bundle.not_included, & &1.kind)
      refute :unknown_resources in Enum.map(export!(p.id, org).not_included, & &1.kind)
    end

    test "RED: a record that belongs to no organisation is not read in clear for the one that asks", %{org: org} do
      p = person(org)
      Repo.query!("ALTER TABLE avf_person ALTER COLUMN avf_org_id DROP NOT NULL")
      Repo.query!("UPDATE avf_person SET avf_org_id = NULL WHERE avf_id = $1", [Ecto.UUID.dump!(p.id)])

      bundle = export!(p.id, org)
      assert %{checked: false, reason: :record_without_organization} = bundle.organization
      assert Enum.all?(bundle.personal_data, &(&1.value == mask()))
      refute inspect(bundle) =~ @email
    end

    test "an operator's clear values rest on the grant for this subject, not on the organisation check", %{org: org} do
      id = Ecto.UUID.generate()
      {:ok, _} = Samen.Vault.store_field(id, :pii_email, :emails, @email, Repo)
      operator = "operator-#{System.unique_integer([:positive])}"
      opts = [plane: :operator, actor: operator, grant: Samen.Reveal.Grants]

      assert [%{value: masked}] = export!(id, org, opts).personal_data
      assert masked == mask()

      {:ok, req} = Samen.Reveal.Grants.request(%{subject_id: id, requestor_id: operator, reason: "subject access"})
      {:ok, _} = Samen.Reveal.Grants.approve(req, %{granted_by: "approver-#{System.unique_integer([:positive])}"})

      bundle = export!(id, org, opts)
      assert [%{value: @email}] = bundle.personal_data
      refute bundle.organization.checked
    end
  end

  describe "what the export does not hold is named" do
    test "clear columns, custom fields, files and other records are named on both planes, without a value", %{org: org} do
      p =
        CrmScopeFixture.Person
        |> Ash.Changeset.for_create(:create, %{org_id: org, display_name: "Visible Name", emails: %{"primary" => @email}})
        |> Ash.create!(authorize?: false)

      Repo.query!(
        "INSERT INTO sca_attachment (sca_id, sca_org_id, sca_person_id, sca_file_name, sca_storage_key, sca_inserted_at, sca_updated_at) " <>
          "VALUES ($1, $2, $3, 'id.pdf', 'orgs/x/id', now(), now()), ($4, $5, $3, 'b.pdf', 'orgs/y/b', now(), now())",
        [Ecto.UUID.bingenerate(), Ecto.UUID.dump!(org), Ecto.UUID.dump!(p.id), Ecto.UUID.bingenerate(), Ecto.UUID.bingenerate()]
      )

      for plane <- [:tenant, :operator] do
        bundle = export!(p.id, org, plane: plane)
        named = Map.new(bundle.not_included, &{&1.kind, &1})

        assert "display_name" in named.record_columns.columns
        refute "emails" in named.record_columns.columns
        assert "SamenCore.Support.CrmScopeFixture.Person" in named.custom_fields.resources
        # the other organisation's file about the same id is not counted here
        assert %{count: 1, resources: ["SamenCore.Support.CrmScopeFixture.Attachment"]} = named.files
        assert named.other_records.note =~ "one record"
        refute inspect(bundle.not_included) =~ "Visible Name"
        refute inspect(bundle.not_included) =~ "orgs/x/id"
        refute_vault_token(inspect(bundle.not_included))
      end
    end

    test "every kind of data the erasure gate discovers has a name here", %{org: org} do
      resources = Samen.Dsar.Records.resources([SamenCore.Support.Completeness.Domain, Samen.AI.Domain])
      id = Ecto.UUID.generate()

      {:ok, _} =
        Samen.NonPii.register(%{
          table_name: "pat_patient",
          column_name: "pat_care_note",
          cleared_by: "a",
          reviewed_by: "b",
          reason: "test",
          subject_column: "pat_subject_id"
        })

      residues = Samen.Erasure.Completeness.discover(resources: resources)
      assert Enum.sort(Map.keys(residues)) == [:custom_bag, :derived_linkable, :derived_summary, :storage_key, :transcript]
      assert residues.derived_linkable != [] and residues.transcript != [] and residues.custom_bag != []

      # the fixture's tables do not exist, so only resources whose files nobody owns are counted
      resources = resources -- [SamenCore.Support.Completeness.File, SamenCore.Support.Completeness.Attachment]
      located = %{modules: [SamenCore.Support.Completeness.Credential]}
      kinds = Samen.Dsar.Records.not_included(id, org, Repo, resources, located) |> Enum.map(& &1.kind) |> Enum.uniq() |> Enum.sort()

      assert kinds == [
               :agent_transcripts,
               :custom_fields,
               :files,
               :lookup_index,
               :other_records,
               :record_columns,
               :reviewed_columns
             ]
    end
  end

  describe "masking of the whole bundle" do
    test "tenant clear, operator without a grant masked, and a leak is detected", %{org: org} do
      p = person(org)
      {:ok, _} = Samen.Vault.store_field(p.id, :pii_secret, :totp_secret, "SEED-PLAINTEXT", Repo)

      tenant = export!(p.id, org)
      assert inspect(tenant) =~ @email
      refute inspect(tenant) =~ "SEED-PLAINTEXT"

      operator = export!(p.id, org, plane: :operator)
      assert_masked_dom!(inspect(operator), [@email, "SEED-PLAINTEXT"])
      refute_vault_token(inspect(operator))
      refute_vault_token(inspect(tenant))
      assert [%{field: "totp_secret", current: false}] = operator.withheld

      # the assertion above can fail: the tenant bundle is the modelled leak
      assert_leak_detected!(inspect(tenant), @email)
    end

    test "the audit line counts what was handed over and what was withheld", %{org: org} do
      p = person(org)
      {:ok, _} = Samen.Vault.store_field(p.id, :pii_secret, :totp_secret, "SEED-PLAINTEXT", Repo)
      export!(p.id, org)

      assert [%{detail: "event=dsar_export plane=tenant fields=2 withheld=1 org_checked=true"}] = export!(p.id, org).audit_trail
    end
  end
end
