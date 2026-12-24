defmodule Samen.OperatorFields.WritersTest do
  @moduledoc """
  Who writes an operator's field, and which one has to be filled in, on the company of the CRM scope (`config/config.exs`):
  `credit_limit` and `renewal_note` are the operator's, `tax_id`, `tier` and `head_office` are opened to the tenant, `tier` is
  required.

  The organisation's own update is in `samen_web/test/samen/web/operator_fields_org_test.exs`.
  """
  # MUTATION_OWNS: samen_core/lib/samen/policy/operator_field_refused.ex
  # MUTATION_OWNS: samen_core/lib/samen/operator_fields/required.ex
  # MUTATION_OWNS: samen_core/lib/samen/transformers/operator_fields_rules.ex
  use ExUnit.Case, async: false

  import Ash.Expr, only: [expr: 1]

  alias Samen.OperatorFields
  alias SamenCore.Support.CrmScopeFixture.Company
  alias SamenCore.TestRepo

  @operator %{samen_operator_write: true}

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    Samen.Kms.FileBacked.simulate_outage(false)
    Samen.Kms.FileBacked.init!()
    org = Ash.UUID.generate()
    company = Company |> Ash.Changeset.for_create(:create, %{name: "Acme", org_id: org}) |> Ash.create!(authorize?: false)
    %{org: org, company: Ash.get!(Company, company.id, authorize?: false)}
  end

  defp actor(org, role, extra \\ %{}), do: Map.merge(%{id: Ash.UUID.generate(), org_id: org, role: role, plane: :tenant}, extra)
  defp key(org), do: actor(org, :admin, %{api_key: %{org_id: org, plane: :tenant, scopes: %{"all" => ["read", "write"]}, minter_role: :owner, expires_at: nil}})

  defp create(org, attrs, opts), do: Company |> Ash.Changeset.for_create(:create, Map.merge(%{name: "New", org_id: org}, attrs), opts) |> Ash.create()
  defp update(company, attrs, opts), do: company |> Ash.Changeset.for_update(:update, attrs, opts) |> Ash.update()
  defp stored(company), do: Ash.get!(Company, company.id, authorize?: false)

  defp required?({:error, error}), do: Enum.any?(error.errors, &match?(%Ash.Error.Changes.Required{field: :x_tier}, &1))
  defp required?(_), do: false

  # a throwaway resource with `fields`, compiled for `fun` and purged
  defp on_subject(fields, fun) do
    subject = SamenCore.Support.VaultDerivedFixture.Subject
    declared = Application.fetch_env!(:samen_core, :operator_fields)
    Application.put_env(:samen_core, :operator_fields, %{inspect(subject) => fields})

    try do
      Code.compile_string("""
      defmodule #{inspect(subject)} do
        use Samen.Resource, otp_app: :samen_core, domain: nil, validate_domain_inclusion?: false, data_layer: AshPostgres.DataLayer, abbrev: "vdu"

        postgres do
          table "vdu_subject"
          repo SamenCore.TestRepo
        end

        actions do
          defaults [:read, :destroy, create: [], update: :*]
        end
      end
      """)

      fun.(subject)
    after
      Application.put_env(:samen_core, :operator_fields, declared)

      for module <- [subject, Module.concat(Inspect, subject)] do
        :code.purge(module)
        :code.delete(module)
      end
    end
  end

  describe "a field that only the operator writes" do
    test "is refused to everybody in the organisation, the owner and an API key included, and the whole write with it", %{org: org, company: company} do
      for actor <- [actor(org, :member), actor(org, :admin), actor(org, :owner), key(org)] do
        assert {:error, %Ash.Error.Forbidden{}} = update(company, %{name: "Changed", x_renewal_note: "mine"}, actor: actor)
        assert %{name: "Acme", x_renewal_note: nil} = stored(company)

        assert {:error, %Ash.Error.Forbidden{}} = create(org, %{x_tier: :gold, x_renewal_note: "mine"}, actor: actor)

        # the same person writes the rest of the record, and the field that is opened to them
        assert {:ok, _} = update(company, %{name: "Acme", x_tier: :gold}, actor: actor)
        assert {:ok, _} = create(org, %{x_tier: :gold}, actor: actor)
      end
    end

    test "is written with the operator's authority, and by the app's own code", %{org: org, company: company} do
      assert {:ok, _} = update(company, %{x_renewal_note: "in May"}, actor: actor(org, :admin), context: @operator)
      assert stored(company).x_renewal_note == "in May"
      assert {:ok, _} = update(company, %{x_renewal_note: "in June"}, authorize?: false)
      assert stored(company).x_renewal_note == "in June"

      assert {:ok, _} = create(org, %{x_renewal_note: "in May"}, actor: actor(org, :member), context: @operator)
    end

    test "is not written on the word of the plane alone, nor when the console says no", %{org: org, company: company} do
      for opts <- [[actor: actor(org, :admin, %{plane: :operator})], [actor: actor(org, :admin), context: %{samen_operator_write: false}]] do
        assert {:error, %Ash.Error.Forbidden{}} = update(company, %{x_renewal_note: "mine"}, opts)
      end
    end

    test "emptying it is a write; leaving it empty on a create is not", %{org: org, company: company} do
      {:ok, _} = update(company, %{x_renewal_note: "in May"}, authorize?: false)
      assert {:error, %Ash.Error.Forbidden{}} = update(stored(company), %{x_renewal_note: nil}, actor: actor(org, :admin))
      assert stored(company).x_renewal_note == "in May"
      assert {:ok, _} = create(org, %{x_renewal_note: nil}, actor: actor(org, :member))
    end

    test "a bulk update is held to it too", %{org: org, company: company} do
      bulk = fn attrs, opts ->
        Company
        |> Ash.Query.filter_input(%{id: %{eq: company.id}})
        |> Ash.bulk_update(:update, attrs, [strategy: [:atomic, :atomic_batches, :stream], return_errors?: true] ++ opts)
      end

      assert %{status: :error} = bulk.(%{x_renewal_note: "mine"}, actor: actor(org, :admin))
      assert stored(company).x_renewal_note == nil
      assert %{status: :success} = bulk.(%{x_renewal_note: "in May"}, actor: actor(org, :admin), context: @operator)
      assert stored(company).x_renewal_note == "in May"
    end

    test "a value the database computes is held to it too", %{org: org, company: company} do
      computed = fn field, opts ->
        company |> Ash.Changeset.for_update(:update, %{}, opts) |> Ash.Changeset.atomic_update(field, {:atomic, expr(name)}) |> Ash.update()
      end

      assert {:error, %Ash.Error.Forbidden{}} = computed.(:x_renewal_note, actor: actor(org, :admin))
      assert stored(company).x_renewal_note == nil
      assert {:ok, _} = computed.(:x_renewal_note, actor: actor(org, :admin), context: @operator)
      assert stored(company).x_renewal_note == "Acme"
      assert {:ok, _} = computed.(:domain, actor: actor(org, :admin))
    end

    test "with the authority, the policies of the resource still decide", %{org: org, company: company} do
      stranger = actor(Ash.UUID.generate(), :admin)
      assert {:error, %Ash.Error.Forbidden{}} = update(company, %{x_renewal_note: "mine"}, actor: stranger, context: @operator)
      assert {:error, %Ash.Error.Forbidden{}} = update(company, %{x_renewal_note: "mine"}, actor: actor(org, :viewer), context: @operator)
    end
  end

  test "a field opened to the tenant is written by a member and not by a viewer", %{org: org, company: company} do
    assert {:error, %Ash.Error.Forbidden{}} = update(company, %{x_tier: :gold}, actor: actor(org, :viewer))
    assert stored(company).x_tier == nil
    assert {:ok, _} = update(company, %{x_tier: :gold}, actor: actor(org, :member))
    assert stored(company).x_tier == :gold
  end

  describe "a required field" do
    test "a person's form and an API key fill it in when they create the record", %{org: org} do
      for opts <- [[actor: actor(org, :member), context: OperatorFields.person_context()], [actor: key(org)]], attrs <- [%{}, %{x_tier: nil}] do
        assert required?(create(org, attrs, opts))
        assert {:ok, _} = create(org, %{x_tier: :gold}, opts)
      end
    end

    test "the framework's own writes do not know it and are not asked", %{org: org, company: company} do
      assert {:ok, _} = create(org, %{}, authorize?: false)
      assert {:ok, _} = create(org, %{}, actor: actor(org, :member))
      assert {:ok, _} = update(company, %{name: "Changed"}, actor: actor(org, :member))
    end

    test "a form that leaves it empty on an older record is refused; an API key may change the rest, and may not empty it", %{org: org, company: company} do
      person = [actor: actor(org, :member), context: OperatorFields.person_context()]
      assert required?(update(company, %{name: "Changed"}, person))
      assert {:ok, _} = update(company, %{name: "Changed"}, actor: key(org))
      assert {:ok, _} = update(company, %{x_tier: :gold}, person)

      company = stored(company)
      assert {:ok, _} = update(company, %{name: "Again"}, person)
      for opts <- [person, [actor: key(org)]], do: assert(required?(update(company, %{x_tier: nil}, opts)))
      assert stored(company).x_tier == :gold
    end

    test "a value that does not fit has one error, its own", %{org: org} do
      assert {:error, %{errors: [%{field: :x_tier} = error]}} = create(org, %{x_tier: :platinum}, actor: key(org))
      refute match?(%Ash.Error.Changes.Required{}, error)
    end

    test "an error on another field does not stand in for it" do
      asked = fn field ->
        Company
        |> Ash.Changeset.new()
        |> Ash.Changeset.set_context(OperatorFields.person_context())
        |> Ash.Changeset.add_error(Ash.Error.Changes.InvalidAttribute.exception(field: field, message: "does not fit"))
        |> OperatorFields.Required.change([], %{actor: nil})
      end

      assert required?({:error, asked.(:name)})
      refute required?({:error, asked.(:x_tier)})
    end

    test "a text of spaces is empty, and a text with a word is not" do
      on_subject([note: [type: :text, not_personal: "a", written_by: :tenant, required: true]], fn subject ->
        missing = fn text ->
          subject
          |> Ash.Changeset.new()
          |> Ash.Changeset.set_context(OperatorFields.person_context())
          |> Ash.Changeset.force_change_attribute(:x_note, text)
          |> OperatorFields.Required.change([], %{actor: nil})
          |> Map.fetch!(:errors)
          |> Enum.map(& &1.field)
        end

        assert missing.("  ") == [:x_note]
        assert missing.("") == [:x_note]
        assert missing.("a word") == []
      end)
    end
  end
end
