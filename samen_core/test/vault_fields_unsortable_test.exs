defmodule Samen.VaultFieldsUnsortableTest do
  @moduledoc """
  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or
  filter keys.

  For every resource that declares a `pii_attribute`, each vault-routed attribute is neither sortable nor
  filterable, an ordinary attribute stays both, and Ash refuses the vault-routed attribute in every place a sort or a
  filter is built: `Ash.Query.sort/2`, `Ash.Query.sort_input/2`, `distinct`, `filter_input/2`, a relationship-path
  sort and an expression sort.
  """
  use ExUnit.Case, async: true

  require Ash.Sort
  require Ash.Query

  alias SamenCore.Support.Clinical.Patient

  defp resources_with_vault_fields do
    :samen_core
    |> Application.spec(:modules)
    |> Enum.filter(&(Code.ensure_loaded?(&1) and Ash.Resource.Info.resource?(&1)))
    |> Enum.map(&{&1, Samen.Pii.Info.pii_attributes(&1)})
    |> Enum.reject(fn {_resource, attrs} -> attrs == [] end)
  end

  defp refused?(%Ash.Query{errors: errors}, error_module), do: Enum.any?(errors, &match?(%^error_module{}, &1))

  test "the fixture set is not empty: the per-resource checks below observe real resources" do
    resources = resources_with_vault_fields()
    assert length(resources) >= 5
    assert Patient in Enum.map(resources, &elem(&1, 0))
  end

  test "every vault-routed attribute of every resource is neither sortable nor filterable" do
    for {resource, attrs} <- resources_with_vault_fields(), %{name: name} <- attrs do
      attribute = Ash.Resource.Info.attribute(resource, name)
      assert attribute.sortable? == false, "#{inspect(resource)}.#{name} is sortable"
      assert attribute.filterable? == false, "#{inspect(resource)}.#{name} is filterable"
    end
  end

  test "an ordinary attribute stays sortable and filterable" do
    attribute = Ash.Resource.Info.attribute(Patient, :consent_on_file)
    assert attribute.sortable?
    assert attribute.filterable?
    assert Ash.Resource.Info.attribute(Patient, :job_title).sortable?
  end

  describe "Ash refuses a vault-routed attribute where a sort is built" do
    test "Ash.Query.sort/2" do
      assert Patient |> Ash.Query.sort(dob: :asc) |> refused?(Ash.Error.Query.UnsortableField)
      refute Patient |> Ash.Query.sort(job_title: :asc) |> refused?(Ash.Error.Query.UnsortableField)
    end

    test "Ash.Query.sort_input/2" do
      assert Patient |> Ash.Query.sort_input("full_name") |> refused?(Ash.Error.Query.UnsortableField)
      refute Patient |> Ash.Query.sort_input("job_title") |> refused?(Ash.Error.Query.UnsortableField)
    end

    test "distinct" do
      assert Patient |> Ash.Query.distinct(:mrn) |> refused?(Ash.Error.Query.UnsortableField)
    end

    test "a relationship-path sort" do
      query = Ash.Query.sort(Patient, [{"primary_provider.full_name", :asc}])
      assert refused?(query, Ash.Error.Query.UnsortableField)
    end

    test "an expression sort, when the read runs" do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.UnsortableField{field: :dob}]}} =
               Patient |> Ash.Query.sort(Ash.Sort.expr_sort(dob, :date)) |> Ash.read(authorize?: false)

      assert {:ok, []} = Patient |> Ash.Query.sort(Ash.Sort.expr_sort(job_title, :string)) |> Ash.read(authorize?: false)
    end
  end

  describe "Ash refuses a vault-routed attribute where a filter is built" do
    test "filter_input/2" do
      query = Ash.Query.filter_input(Patient, %{"mrn" => %{"is_nil" => false}})
      assert refused?(query, Ash.Error.Query.InvalidFilterReference)
      query = Ash.Query.filter_input(Patient, %{"job_title" => %{"is_nil" => false}})
      refute refused?(query, Ash.Error.Query.InvalidFilterReference)
    end

    test "a relationship path" do
      query = Ash.Query.filter_input(Patient, %{"primary_provider" => %{"full_name" => %{"is_nil" => false}}})
      assert refused?(query, Ash.Error.Query.InvalidFilterReference)
    end

    test "a filter expression" do
      query = Ash.Query.filter(Patient, not is_nil(dob))
      assert refused?(query, Ash.Error.Query.InvalidFilterReference)
    end
  end
end
