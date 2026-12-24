defmodule Samen.Web.OperatorFieldsCsvSearchTest do
  @moduledoc """
  The operator's fields in the CSV export and import, and in search.

  The export has every one, the vaulted ones masked per plane. An import maps the ones the organisation's people write. Search finds
  a clear one that is registered, in its own organisation only, and a vaulted one can neither be registered nor matched.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  alias Samen.Web.{Csv, Plane}
  alias Samen.WebTest.Primitives.SearchIndex
  alias Samen.WebTest.Records.{Item, Loose}
  alias Samen.WebTest.Repo

  @secret "NW-TAX-CANARY-5512"
  @needle "quokkaremark"

  setup do
    %{org: Ash.UUID.generate(), other: Ash.UUID.generate()}
  end

  defp tenant(org), do: Plane.scope(Plane.tenant(), org)
  defp operator(org), do: Plane.scope(Plane.operator("op-1", org, "operator-fields-session"), org)

  defp item!(org, attrs), do: Item |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org)) |> Ash.create!(authorize?: false)

  defp export!(scope) do
    {:ok, csv} = Csv.export(Item, scope, repo: Repo)
    [header, row] = Csv.parse(csv)
    {header |> Enum.zip(row) |> Map.new(), csv}
  end

  describe "the export" do
    setup %{org: org} do
      item!(org, %{name: "one", x_limit: "EUR 5000", x_tax_id: @secret, x_remark: "in May"})
      :ok
    end

    test "green: the organisation's own export has every field, the vaulted one in clear", %{org: org} do
      {row, csv} = export!(tenant(org))
      assert %{"x_limit" => "EUR 5000", "x_remark" => "in May"} = row
      assert_plane_clear!(row["x_tax_id"], @secret)
      refute_vault_token(csv)
    end

    test "red: the operator's export has the mask", %{org: org} do
      {row, csv} = export!(operator(org))
      assert %{"x_limit" => "EUR 5000", "x_tax_id" => "••••"} = row
      assert_masked_dom!(csv, [@secret])
      refute_vault_token(csv)
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", %{org: org} do
      {_, clear} = export!(tenant(org))
      {_, masked} = export!(operator(org))
      assert_leak_detected!(clear, @secret)
      refute masked =~ @secret
    end
  end

  describe "the import" do
    test "maps the fields the organisation's people write; a value in the operator's field refuses the file", %{org: org} do
      assert {:error, {:bad_mapping, ["x_limit"]}} = Csv.import(Item, tenant(org), csv: "name,x_limit\nOne,\nTwo,EUR 9\n")
      assert Ash.count!(Item, authorize?: false) == 0

      assert {:ok, %{created: 1, errors: []}} = Csv.import(Item, tenant(org), csv: "name,x_tax_id,x_remark\nOne,#{@secret},in May\n")
      {row, _} = export!(tenant(org))
      assert %{"x_tax_id" => @secret, "x_remark" => "in May"} = row
    end

    test "an export without values in the operator's field imports again", %{org: org, other: other} do
      item!(org, %{name: "one", x_tax_id: @secret, x_remark: "in May"})
      {:ok, csv} = Csv.export(Item, tenant(org), repo: Repo)
      assert csv =~ "x_limit"
      assert {:ok, %{created: 1, errors: []}} = Csv.import(Item, tenant(other), csv: csv)
      {row, _} = export!(tenant(other))
      assert %{"name" => "one", "x_tax_id" => @secret, "x_remark" => "in May", "x_limit" => ""} = row
    end

    test "a row without a required field is an error of that row", %{org: org} do
      csv = "name,x_region\nOne,north\nTwo,\nThree,nowhere\n"
      assert {:ok, %{created: 1, errors: [%{row: 2, error: missing}, %{row: 3, error: wrong}]}} = Csv.import(Loose, tenant(org), csv: csv)
      assert missing == "x_region is required"
      assert wrong == "x_region is invalid"
    end
  end

  describe "search" do
    setup %{org: org, other: other} do
      for id <- [org, other], do: register!(id, "x_remark")
      item!(org, %{name: "ours", x_remark: "#{@needle} ours", x_tax_id: @secret})
      item!(other, %{name: "theirs", x_remark: "#{@needle} theirs"})
      :ok
    end

    defp register!(org, field) do
      attrs = %{resource_name: inspect(Item), field_name: field, vector_column: "wrr_search_vector", enabled: true, ts_config: "english", org_id: org}
      SearchIndex |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false)
    end

    defp search(scope, term), do: Samen.Search.query(scope, term, resources: [Item], search_index: SearchIndex, repo: Repo)

    test "finds a registered field, and one organisation's value never appears in another's search", %{org: org, other: other} do
      assert [%{display: %{x_remark: "#{@needle} ours"}}] = search(tenant(org), @needle)
      assert [%{display: %{x_remark: "#{@needle} theirs"}}] = search(tenant(other), @needle)
      assert search(tenant(org), "theirs") == []
    end

    test "a vaulted field is not registered and not matched, and its value is resolved per plane in a hit", %{org: org} do
      assert_raise ArgumentError, ~r/x_tax_id/, fn -> Samen.Scopes.Primitives.SearchIndexGuard.assert_no_pii_column(Item, "x_tax_id") end
      assert Samen.Scopes.Primitives.SearchIndexGuard.assert_no_pii_column(Item, "x_remark") == :ok

      # a row that names it anyway is not searched
      Ash.Seed.seed!(SearchIndex, %{resource_name: inspect(Item), field_name: "x_tax_id", vector_column: "wrr_search_vector", enabled: true, ts_config: "english", org_id: org})
      assert search(tenant(org), @secret) == []

      [clear] = search(tenant(org), @needle)
      [masked] = search(operator(org), @needle)
      assert_plane_clear!(clear.record.x_tax_id, @secret)
      assert_plane_masked!(masked.record.x_tax_id, @secret)
      assert_leak_detected!("<td>#{clear.record.x_tax_id}</td>", @secret)
    end
  end
end
