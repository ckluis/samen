defmodule Samen.OperatorFieldsTest do
  @moduledoc """
  Fields an operator adds to a resource of the framework, on a real one: `Company` of the CRM scope, with the declarations in
  `config/config.exs` and the migration `mix samen.gen.operator_fields` wrote for them.

  The vaulted field has the three masking proofs of `Samen.MaskingCase`, and the subject's export and erasure include it.
  """
  # MUTATION_OWNS: samen_core/lib/samen/transformers/materialize_pii.ex
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  alias SamenCore.Support.CrmScopeFixture
  alias SamenCore.Support.CrmScopeFixture.Company
  alias SamenCore.TestRepo

  @secret "NL-8812.44.109"
  @address %{line1: "7 Quay Street", city: "Rotterdam", region: "ZH", postal_code: "3011", country: "NL"}

  defmodule NoGrant do
    def granted?(_), do: false
  end

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    Samen.Kms.FileBacked.simulate_outage(false)
    Samen.Kms.FileBacked.init!()
    %{org: Ash.UUID.generate()}
  end

  defp create(org, attrs) do
    Company |> Ash.Changeset.for_create(:create, Map.merge(%{name: "Acme", org_id: org}, attrs)) |> Ash.create(authorize?: false)
  end

  # what a default read answers
  defp read(%Company{id: id}), do: Ash.get!(Company, id, authorize?: false)

  defp create!(org, attrs) do
    {:ok, company} = create(org, attrs)
    read(company)
  end

  defp raw(id) do
    %{rows: [row], columns: columns} = TestRepo.query!("SELECT * FROM scc_company WHERE scc_id = $1", [Ecto.UUID.dump!(id)])
    columns |> Enum.zip(row) |> Map.new()
  end

  test "each field has its own column and a catalogue row" do
    columns = for %{logical_name: "x_" <> _} = field <- Samen.Catalog.fields(Company), do: field.column_name
    assert columns == ["pii_scc_x_tax_id", "scc_x_credit_limit", "scc_x_head_office", "scc_x_renewal_note", "scc_x_tier"]

    %{rows: rows} = TestRepo.query!("SELECT fld_column_name, fld_logical_name, fld_type FROM fld_field WHERE fld_table_name = 'scc_company' AND fld_logical_name LIKE 'x\\_%'")
    expected = for %{logical_name: "x_" <> _} = field <- Samen.Catalog.fields(Company), do: [field.column_name, field.logical_name, field.type]
    assert Enum.sort(rows) == Enum.sort(expected)
  end

  test "create and update write them, clear ones in clear and vaulted ones as a token", %{org: org} do
    company = create!(org, %{x_credit_limit: Money.new(:EUR, "5000"), x_tier: :gold, x_renewal_note: "in May", x_tax_id: @secret, x_head_office: @address})
    row = raw(company.id)

    assert row["scc_x_tier"] == "gold"
    assert row["scc_x_renewal_note"] == "in May"
    Samen.VaultTokenAssert.assert_vault_token(row["pii_scc_x_tax_id"])
    Samen.VaultTokenAssert.assert_vault_token(row["scc_x_head_office"])
    refute inspect(row) =~ @secret
    refute inspect(row) =~ "Quay Street"

    updated = company |> Ash.Changeset.for_update(:update, %{x_tier: :silver}) |> Ash.update!(authorize?: false) |> read()
    assert updated.x_tier == :silver
    assert Money.equal?(updated.x_credit_limit, Money.new(:EUR, "5000"))
  end

  test "a value outside the closed list is refused; a record without any of the fields is not", %{org: org} do
    assert {:error, error} = create(org, %{x_tier: :platinum})
    assert Exception.message(error) =~ "x_tier"
    assert %{x_tier: nil, x_tax_id: nil} = create!(org, %{})
  end

  test "no field is public: what serves public attributes shows none of them" do
    names = Enum.map(Samen.Info.operator_fields(Company), & &1.name)
    assert length(names) == 5
    assert Enum.map(Ash.Resource.Info.public_attributes(Company), & &1.name) -- names == Enum.map(Ash.Resource.Info.public_attributes(Company), & &1.name)
    assert :name in Enum.map(Ash.Resource.Info.public_attributes(Company), & &1.name)
  end

  describe "masking" do
    setup %{org: org} do
      %{company: create!(org, %{x_tax_id: @secret, x_renewal_note: "in May"})}
    end

    test "green: the tenant plane reads the vaulted field in clear", %{company: company} do
      resolved = resolve_on_plane(company, Company, :tenant, repo: TestRepo)
      assert_plane_clear!(resolved.x_tax_id, @secret)
    end

    test "red: the operator without a grant sees the mask, and the field declared not personal in clear", %{company: company} do
      resolved = resolve_on_plane(company, Company, :operator, repo: TestRepo, grant: NoGrant)
      assert_plane_masked!(resolved.x_tax_id, @secret)
      assert resolved.x_renewal_note == "in May"
      assert_masked_dom!("<td>#{resolved.x_tax_id}</td>", [@secret])
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", %{company: company} do
      clear = resolve_on_plane(company, Company, :tenant, repo: TestRepo).x_tax_id
      masked = resolve_on_plane(company, Company, :operator, repo: TestRepo, grant: NoGrant).x_tax_id
      assert_two_plane!(clear, masked, @secret)
      assert_leak_detected!("<td>#{clear}</td>", @secret)
    end
  end

  test "the export holds the vaulted field and names the clear ones; the erasure makes it unreadable", %{org: org} do
    company = create!(org, %{x_tax_id: @secret, x_renewal_note: "in May"})
    other = create!(org, %{x_tax_id: "NL-other"})
    export = fn id -> Samen.Dsar.export_subject(id, repo: TestRepo, plane: :tenant, org_id: org, domains: [CrmScopeFixture]) end

    assert {:ok, bundle} = export.(company.id)
    assert [%{value: @secret}] = bundle.personal_data
    assert %{columns: columns} = Enum.find(bundle.not_included, &(&1.kind == :record_columns))
    assert "x_renewal_note" in columns
    refute "x_tax_id" in columns

    assert {:ok, _} = Samen.Erasure.shred(company.id, repo: TestRepo, org_id: org)

    assert {:ok, %{personal_data: [%{value: "[shredded]"}]}} = export.(company.id)
    refute resolve_on_plane(read(company), Company, :tenant, repo: TestRepo).x_tax_id == @secret
    # the erasure was of one subject
    assert {:ok, %{personal_data: [%{value: "NL-other"}]}} = export.(other.id)
  end

  test "the reason of a clear text or date field is ready for the two-person clearance" do
    assert [%{table_name: "scc_company", column_name: "scc_x_renewal_note", subject_column: "scc_id", reason: "a date we agreed with the company"} = attrs] =
             Samen.OperatorFields.clearances(Company)

    flagged = fn entries -> for f <- Samen.PiiClassify.scan_resource(Company, MapSet.new(), entries), do: f.column_name end
    assert "scc_x_renewal_note" in flagged.([])
    refute "pii_scc_x_tax_id" in flagged.([])

    assert {:error, :self_review} = Samen.NonPii.register(Map.merge(attrs, %{cleared_by: "a", reviewed_by: "a", repo: TestRepo}))
    assert {:ok, entry} = Samen.NonPii.register(Map.merge(attrs, %{cleared_by: "a", reviewed_by: "b", repo: TestRepo}))
    refute "scc_x_renewal_note" in flagged.([entry])
  end
end
