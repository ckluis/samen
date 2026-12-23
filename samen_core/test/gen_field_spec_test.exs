defmodule Samen.Gen.FieldSpecTest do
  @moduledoc "What a field spec on the command line means, and what is refused before anything is written."
  use ExUnit.Case, async: true

  alias Samen.Gen.FieldSpec

  defp refused(spec), do: assert_raise(ArgumentError, fn -> FieldSpec.parse!(spec) end).message

  test "a spec holds its name, type, values, target and modifiers" do
    assert %{name: "number", type: "string", required?: true, vault?: false} = FieldSpec.parse!("number:string:required")
    assert %{values: ~w(draft sent), default: "draft"} = FieldSpec.parse!("status:enum:draft,sent:default=draft")
    assert %{target: "Crm.Client"} = ref = FieldSpec.parse!("client:ref:Crm.Client")
    assert {FieldSpec.attribute(ref), FieldSpec.column(ref, "inv")} == {"client_id", "inv_client_id"}
    assert FieldSpec.column(FieldSpec.parse!("mail:email:vault"), "inv") == "pii_inv_mail"
  end

  test "every type has a description the catalog accepts, a sample, and a column" do
    for type <- FieldSpec.types() do
      arg = %{"enum" => ":a,b", "ref" => ":Client", "email" => ":vault", "phone" => ":vault"}[type] || ""
      field = FieldSpec.parse!("field_one:#{type}#{arg}")
      assert FieldSpec.description_problems(field) == [], type
      assert FieldSpec.column_type(field) =~ ":"
      if type != "ref", do: assert({_, _} = FieldSpec.sample(field))
    end
  end

  test "personal data by type needs the vault" do
    assert refused("contact:email") =~ "Write `contact:email:vault`"
    assert refused("mobile:phone:clear") =~ "Write `mobile:phone:vault`"
    assert %{vault?: true} = FieldSpec.parse!("contact:email:vault")
  end

  test "a name the gate knows as personal data is refused in clear, and :clear does not help where the gate would refuse" do
    assert Samen.PiiClassify.identifier_name?("birth_date")
    assert refused("birth_date:date") =~ "Write `birth_date:date:vault`"
    assert refused("birth_date:date:clear") =~ "the gate refuses it in clear"
    assert %{vault?: true} = FieldSpec.parse!("birth_date:date:vault")
    # The positive control: the same type under a name that is not personal data.
    assert %{vault?: false} = FieldSpec.parse!("due_on:date")
  end

  test "for a type the gate does not judge by name, the person decides" do
    assert Samen.PiiClassify.identifier_name?("phone_verified")
    assert refused("phone_verified:boolean") =~ "`:clear`"
    assert %{clear?: true} = FieldSpec.parse!("phone_verified:boolean:clear")
  end

  test "the vault takes only what it returns in a form that can be saved again" do
    assert refused("salary:money:vault") =~ "not money"
    assert refused("note:text:vault:clear") =~ "not both"
    assert refused("code:string:vault:default=x") =~ "no default"
  end

  test "names, types and modifiers that cannot be built are refused with what to write" do
    assert refused("due") =~ "name:type"
    assert refused("Due:date") =~ "lower case"
    assert refused("org_id:string") =~ "taken by the framework"
    assert refused("org:ref:Org") =~ "taken by the framework"
    assert refused("size:strnig") =~ "there is no type `strnig`"
    assert refused("home:address") =~ "state its parts"
    assert refused("size:string:requird") =~ "`requird` is not one of"
    assert refused("status:enum:draft") =~ "two or more"
    assert refused("status:enum:a,nil") =~ "two or more"
    assert refused("client:ref") =~ "client:ref:Client"
  end

  test "a default is a value of the type" do
    assert refused("count:integer:default=many") =~ "not a value of integer"
    assert refused("status:enum:a,b:default=c") =~ "not a value of enum"
    assert refused("due_on:date:default=today") =~ "a default works for"
    assert "3" == "count:integer:default=3" |> FieldSpec.parse!() |> FieldSpec.default_source(:column)
    assert to_string(Samen.Type.Priority.rank(:normal)) == "rank:priority:default=normal" |> FieldSpec.parse!() |> FieldSpec.default_source(:column)
  end

  test "a name may be stated once, a reference's column included" do
    assert_raise ArgumentError, ~r/stated twice/, fn -> FieldSpec.parse_all!(["a_field:date", "a_field:string"]) end
    assert_raise ArgumentError, ~r/client_id is stated twice/, fn -> FieldSpec.parse_all!(["client:ref:Client", "client_id:string"]) end
  end

  test "a person's own description replaces the generated one, for a field that is stated" do
    [field] = FieldSpec.describe!(FieldSpec.parse_all!(["due_on:date"]), ["due_on=Day the client = payer must have paid"])
    assert FieldSpec.description(field) == "Day the client = payer must have paid"
    assert_raise ArgumentError, ~r/one of the stated fields/, fn -> FieldSpec.describe!([field], ["paid_on=Day it was paid"]) end
  end
end
