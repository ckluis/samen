defmodule Samen.OperatorFields.DeclarationTest do
  @moduledoc """
  What a declaration under `config :samen_core, :operator_fields` may say, and on which resource (ADR-058 §6).

  Each refusal is a compile error of the resource, next to a declaration that differs in the refused part only and compiles.
  The cases compile a throwaway resource (abbrev `vdu`) and purge it.
  """
  use ExUnit.Case, async: false

  alias Samen.OperatorFields
  alias Spark.Dsl.Transformer

  @subject SamenCore.Support.VaultDerivedFixture.Subject
  @key inspect(@subject)

  defp declare(fields, key \\ @key) do
    before = Application.fetch_env!(:samen_core, :operator_fields)
    on_exit(fn -> Application.put_env(:samen_core, :operator_fields, before) end)
    Application.put_env(:samen_core, :operator_fields, %{key => fields})
  end

  # :compiled with what `reader` answers about the resource, or the message of the compile error
  defp compile(body \\ "", reader \\ fn _ -> nil end, table \\ ~s(table "vdu_subject"), authorizer \\ "Ash.Policy.Authorizer") do
    Code.compile_string("""
    defmodule #{@key} do
      use Samen.Resource, otp_app: :samen_core, domain: nil, validate_domain_inclusion?: false,
        data_layer: AshPostgres.DataLayer, authorizers: [#{authorizer}], abbrev: "vdu"

      postgres do
        #{table}
        repo SamenCore.TestRepo
      end

      actions do
        defaults [:read, :destroy, create: [], update: :*]
        create :import, accept: []
      end

      #{if authorizer != "", do: "policies do\n bypass always() do\n authorize_if always()\n end\n end"}

      #{body}
    end
    """)

    {:compiled, reader.(@subject)}
  rescue
    e in [CompileError, Spark.Error.DslError] -> Exception.message(e)
  after
    for module <- [@subject, Module.concat(Inspect, @subject)] do
      :code.purge(module)
      :code.delete(module)
    end
  end

  defp attribute(name), do: &Ash.Resource.Info.attribute(&1, name)

  describe "a field says where its value is kept" do
    test "no privacy statement, or both, is a compile error that names the field and the two ways out" do
      declare(credit_limit: [type: :money])
      message = compile()
      assert message =~ "#{@key}: operator field `credit_limit`"
      assert message =~ "`vault: :pii_…`"
      assert message =~ "`not_personal: \"<reason>\"`"

      declare(credit_limit: [type: :money, not_personal: "a commercial term", vault: :pii_credit])
      assert compile() =~ "operator field `credit_limit`"

      declare(credit_limit: [type: :money, not_personal: "  "])
      assert compile() =~ "`not_personal:` takes the reason as text"

      for vault <- ["pii_credit", true, false, nil] do
        declare(credit_limit: [type: :money, vault: vault])
        assert compile() =~ "`vault:` takes the name of a vault"
      end

      declare(credit_limit: [type: :money, not_personal: "a commercial term"])
      assert {:compiled, _} = compile()
    end

    test "an e-mail address, a phone number and a postal address are always kept in a vault" do
      for type <- [:email, :phone, :address] do
        declare(contact: [type: type, not_personal: "a shared inbox"])
        assert compile() =~ "`#{type}` is kept in a vault"

        declare(contact: [type: type, vault: :pii_contact])
        assert {:compiled, %{type: Samen.Type.VaultField}} = compile("", attribute(:x_contact))
      end
    end
  end

  describe "the type" do
    test "every type of the menu compiles to its attribute" do
      for {type, module, storage} <- [
            {:string, Ash.Type.String, :text},
            {:text, Ash.Type.String, :text},
            {:number, Ash.Type.Decimal, :decimal},
            {:date, Ash.Type.Date, :date},
            {:boolean, Ash.Type.Boolean, :boolean},
            {:money, Samen.Type.Money, :money_with_currency},
            {:percent, Samen.Type.Percent, :decimal},
            {:score, Samen.Type.Score, :decimal},
            {:duration, Samen.Type.Duration, :integer},
            {:priority, Samen.Type.Priority, :integer},
            {:url, Samen.Type.URL, :text}
          ] do
        declare(thing: [type: type, not_personal: "test"])
        assert {:compiled, %{type: ^module, allow_nil?: true, public?: false}} = compile("", attribute(:x_thing))
        assert {:compiled, [%{storage: ^storage}]} = compile("", &OperatorFields.columns/1)
      end
    end

    test "a type outside the menu is refused with the menu" do
      declare(thing: [type: :map, not_personal: "test"])
      message = compile()
      assert message =~ "type :map"
      assert message =~ ":money"
      assert message =~ ":choice"
    end

    test "a closed list needs its values, only a closed list has them, and it is not kept in a vault" do
      declare(tier: [type: :choice, not_personal: "test"])
      assert compile() =~ "`values:`"
      declare(tier: [type: :choice, values: [], not_personal: "test"])
      assert compile() =~ "`values:`"
      declare(tier: [type: :choice, values: ["gold"], not_personal: "test"])
      assert compile() =~ "`values:`"
      declare(tier: [type: :choice, values: [:gold, :gold], not_personal: "test"])
      assert compile() =~ "`values:`"
      declare(tier: [type: :text, values: [:gold], not_personal: "test"])
      assert compile() =~ "`values:`"
      declare(tier: [type: :choice, values: [:gold], vault: :pii_tier])
      assert compile() =~ "is not kept in a vault"

      declare(tier: [type: :choice, values: [:gold, :silver], not_personal: "test"])
      assert {:compiled, %{type: Ash.Type.Atom, constraints: constraints}} = compile("", attribute(:x_tier))
      assert constraints[:one_of] == [:gold, :silver]
    end
  end

  describe "the declaration" do
    test "a name is lowercase letters, digits and underscores, without the prefix the framework adds" do
      for name <- [:x_limit, :Limit, :"credit-limit", :"1st", String.to_atom(String.duplicate("a", 41))] do
        declare([{name, [type: :text, not_personal: "test"]}])
        assert compile() =~ "is not a name for an operator field", inspect(name)
      end

      declare([{String.to_atom(String.duplicate("a", 40)), [type: :text, not_personal: "test"]}])
      assert {:compiled, _} = compile()
    end

    test "a name declared twice, an unknown option and a wrong shape are refused" do
      declare(limit: [type: :text, not_personal: "a"], limit: [type: :date, not_personal: "b"])
      assert compile() =~ "`limit` is declared twice"

      declare(limit: [type: :text, not_personal: "a", colour: :red])
      assert compile() =~ "unknown option `colour`"

      declare(limit: :text)
      assert compile() =~ "takes a keyword list"

      declare(%{limit: [type: :text, not_personal: "a"]})
      assert compile() =~ "takes a keyword list"

      declare([limit: [type: :text, not_personal: "a"]], @subject)
      assert compile() =~ "the name of the resource as text"

      declare(limit: [type: :text, not_personal: "a", label: 7])
      assert compile() =~ "`label:` is text"
    end

    test "who writes a field is the operator unless the declaration opens it" do
      declare(limit: [type: :text, not_personal: "a"], note: [type: :text, not_personal: "a", written_by: :tenant], tax_id: [type: :text, vault: :pii_tax_id])
      assert {:compiled, [:x_limit, :x_tax_id]} = compile("", &OperatorFields.operator_written/1)

      for writer <- [:anybody, "tenant", nil, true] do
        declare(limit: [type: :text, not_personal: "a", written_by: writer])
        assert compile() =~ "`written_by:` is `:operator` or `:tenant`"
      end
    end

    test "a field that only the operator writes needs a resource with policies" do
      bare = fn -> compile("", fn _ -> nil end, ~s(table "vdu_subject"), "") end
      for option <- [[], [written_by: :operator]] do
        declare(limit: [type: :text, not_personal: "a"] ++ option)
        assert bare.() =~ "has no policies"
        assert {:compiled, _} = compile()
      end

      declare(limit: [type: :text, not_personal: "a", written_by: :tenant])
      assert {:compiled, _} = bare.()
    end

    test "a required field is one the people of the organisation write" do
      declare(limit: [type: :text, not_personal: "a", required: true])
      assert compile() =~ "say `written_by: :tenant` too"

      declare(limit: [type: :text, not_personal: "a", required: true, written_by: :tenant], note: [type: :text, not_personal: "a", required: false])
      assert {:compiled, [:x_limit]} = compile("", &OperatorFields.required/1)
    end

    test "`required:` and `api:` are true or false" do
      for option <- [:required, :api], value <- ["yes", nil, 1] do
        declare([{:limit, [{:type, :text}, {:not_personal, "a"}, {:written_by, :tenant}, {option, value}]}])
        assert compile() =~ "`#{option}:` is true or false"
      end
    end

    test "`api: true` on a resource without JSON:API is refused instead of ignored" do
      declare(limit: [type: :text, not_personal: "a", api: true])
      assert compile() =~ "needs a resource exposed over JSON:API"
      declare(limit: [type: :text, not_personal: "a", api: false])
      assert {:compiled, _} = compile()
    end

    test "the rules are laid on after the fields exist, and do not wait for any other step" do
      assert Samen.Transformers.OperatorFieldsRules.after?(Samen.Transformers.OperatorFields)
      refute Samen.Transformers.OperatorFieldsRules.after?(Samen.Transformers.MaterializePii)
    end

    test "over JSON:API a resource shows its own list and the fields with `api: true`, never the others" do
      # this project has no JSON:API library, so the transformer is given the state such a resource has
      declare(limit: [type: :text, not_personal: "a"], note: [type: :text, not_personal: "a"])
      assert {:compiled, [limit, note]} = compile("", &Samen.Info.operator_fields/1)

      declare([])
      assert {:compiled, state} = compile("", & &1.spark_dsl_config())

      exposed =
        state
        |> Transformer.persist(:spark_extensions, [AshJsonApi.Resource])
        |> Transformer.set_option([:samen], :operator_fields, [%{limit | api: true}, note])

      own_list = Transformer.set_option(exposed, [:json_api], :show_fields, [:id])
      assert {:ok, shown} = Samen.Transformers.OperatorFields.transform(own_list)
      assert Transformer.get_option(shown, [:json_api], :show_fields) == [:id, :x_limit]
      assert for(%{name: name, public?: public?} <- Transformer.get_entities(shown, [:attributes]), OperatorFields.name?(name), do: {name, public?}) |> Enum.sort() ==
               [x_limit: true, x_note: false]

      # a resource that states no list gets none made up
      assert {:ok, none} = Samen.Transformers.OperatorFields.transform(exposed)
      assert Transformer.get_option(none, [:json_api], :show_fields) == nil
    end

    test "the label is the declared one, or the name as words" do
      declare(credit_limit: [type: :text, not_personal: "a"], vat: [type: :text, not_personal: "a", label: "VAT number"])
      assert {:compiled, fields} = compile("", &Samen.Info.operator_fields/1)
      assert Enum.map(fields, &{&1.name, &1.label}) == [x_credit_limit: "Credit limit", x_vat: "VAT number"]
    end

    test "a resource the config does not name has no operator field" do
      declare([limit: [type: :text, not_personal: "a"]], "SamenCore.Support.VaultDerivedFixture.Other")
      assert {:compiled, []} = compile("", &Samen.Info.operator_fields/1)
    end
  end

  describe "the resource" do
    test "the primary create and update accept the fields; a create that accepts nothing stays as it is" do
      declare(limit: [type: :text, not_personal: "a"], tax_id: [type: :text, vault: :pii_tax_id])

      accepts = fn resource ->
        Map.new([:create, :update, :import], &{&1, Ash.Resource.Info.action(resource, &1).accept})
      end

      assert {:compiled, accepts} = compile("attributes do\n attribute :label, :string, public?: true\n end", accepts)
      assert accepts.create == []
      assert accepts.import == []
      assert [:x_limit, :x_tax_id] -- accepts.update == []
      assert :label in accepts.update
    end

    test "the fields are added after Ash has expanded what each action accepts, and that is the only order asked for" do
      alias Samen.Transformers.OperatorFieldsAccept
      assert OperatorFieldsAccept.after?(Ash.Resource.Transformers.DefaultAccept)
      refute OperatorFieldsAccept.after?(Ash.Resource.Transformers.CacheActionInputs)
    end

    test "the refusal comes before every policy of the resource, a bypass included" do
      declare(limit: [type: :text, not_personal: "a"])
      conditions = fn resource -> for policy <- Ash.Policy.Info.policies(resource), do: {policy.bypass? == true, policy.condition} end

      assert {:compiled, [{false, [{Samen.Policy.OperatorFieldRefused, _}]}, {true, _}]} = compile("", conditions)

      declare(limit: [type: :text, not_personal: "a", written_by: :tenant])
      assert {:compiled, [{true, _}]} = compile("", conditions)
    end

    test "a framework attribute, vaulted or not, may not be named x_…" do
      declare([])
      plain = "attributes do\n attribute :x_limit, :string\n end"
      vaulted = "pii do\n vault :pii_limit\n pii_attribute :x_limit, :string, vault: :pii_limit\n end"

      related = "relationships do\n belongs_to :x_limit, SamenCore.Support.Clinical.Patient\n end"

      for body <- [plain, vaulted, related] do
        message = compile(body)
        assert message =~ "x_limit"
        assert message =~ "names that start with `x_` belong to the operator's fields"
      end

      assert {:compiled, _} = compile(String.replace(plain, "x_limit", "limit"))
      assert {:compiled, _} = compile(String.replace(vaulted, "x_limit", "limit"))
      assert {:compiled, _} = compile(String.replace(related, "x_limit", "limit"))
    end

    test "a field on a sign-in record is refused; the same resource without it compiles" do
      for body <- [
            "attributes do\n attribute :password_hash, :string\n end",
            "attributes do\n attribute :token_digest, :string\n end",
            "attributes do\n attribute :key_value, :string\n attribute :failure_count, :integer\n end"
          ] do
        declare(note: [type: :text, not_personal: "a"])
        assert compile(body) =~ "holds sign-in data"

        declare([])
        assert {:compiled, _} = compile(body)
      end
    end

    test "a vaulted field on a resource that is written with an upsert is refused; a clear one, or the same resource without the upsert, compiles" do
      body = "actions do\n create :record, accept: [], upsert?: true, upsert_identity: :one\n end\n identities do\n identity :one, [:id], pre_check_with: nil\n end"
      vaulted = [note: [type: :text, vault: :pii_note]]

      declare(vaulted)
      assert compile(body) =~ "an upsert cannot fill the vault"
      assert {:compiled, _} = compile(String.replace(body, "upsert?: true", "upsert?: false"))
      declare(note: [type: :text, not_personal: "a"])
      assert {:compiled, _} = compile(body)
    end

    test "the framework's five sign-in resources are recognised, its other identity resources are not" do
      names = fn role ->
        source = File.read!(Path.expand("../../lib/samen/scopes/identity/blueprint.ex", __DIR__))
        [_, rest] = String.split(source, "defmacro define_#{role}(", parts: 2)
        [body | _] = String.split(rest, "\n  defmacro ", parts: 2)
        for [_, name] <- Regex.scan(~r/attribute\(:(\w+)/, body), do: String.to_atom(name)
      end

      for role <- ~w(credential session auth_token api_key login_failure), do: assert(OperatorFields.sign_in?(names.(role)), role)
      for role <- ~w(org user membership), do: refute(OperatorFields.sign_in?(names.(role)), role)
    end

    test "a resource without a table is refused" do
      declare(note: [type: :text, not_personal: "a"])
      assert compile("", fn _ -> nil end, "") =~ "has no table"
      assert {:compiled, _} = compile()
    end

    test "a card number is refused whoever declares it" do
      declare(card_number: [type: :text, not_personal: "a"])
      assert compile() =~ "card_number"
    end
  end
end
