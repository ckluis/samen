defmodule Samen.DataMap.OrganizationTest do
  @moduledoc "The data map of one organization: what is in it, what is left out, and the CSV."
  use ExUnit.Case, async: false

  alias Samen.DataMap.Organization
  alias Samen.Scopes.{Crm, Docs, Identity, Primitives, Support}
  alias SamenCore.Support.OrgAnalyticsFixture.{CrossTenant, Metric}

  defp put(key, value) do
    before = Application.fetch_env(:samen_core, key)
    Application.put_env(:samen_core, key, value)

    on_exit(fn ->
      case before do
        {:ok, was} -> Application.put_env(:samen_core, key, was)
        :error -> Application.delete_env(:samen_core, key)
      end
    end)
  end

  defp names(opts), do: opts |> Organization.kinds() |> Enum.map(& &1.resource)
  defp kind(opts, module), do: opts |> Organization.kinds() |> Enum.find(&(&1.resource == inspect(module)))

  test "a kind has the label and description of the catalog, and its personal fields are those of the vault" do
    person = kind([domains: [Crm]], Crm.Person)
    assert person.label != "" and is_binary(person.description)
    declared = Crm.Person |> Samen.Pii.Info.pii_attributes() |> Enum.map(&to_string(&1.name)) |> Enum.sort()
    assert person.personal |> Enum.map(& &1.name) |> Enum.sort() == declared
    assert declared != []
    assert Enum.all?(person.personal, &(&1 in person.fields))
    # CONTROL: a field in clear is listed, and not as a personal one
    assert %{personal: false} = Enum.find(person.fields, &(&1.name == "title" or not &1.personal))
    for %{name: name} <- person.fields, do: refute(name in Samen.DataMap.universal_fields())
  end

  test "the kinds with personal fields come first, each group by its label" do
    kinds = Organization.kinds(domains: [Crm, Identity])
    assert {personal, rest} = Enum.split_while(kinds, &(&1.personal != []))
    assert personal != [] and rest != []
    assert Enum.all?(rest, &(&1.personal == []))
    for group <- [personal, rest], do: assert(group == Enum.sort_by(group, &{&1.label, &1.resource}))
  end

  test "the operator's notes about accounts and the aggregate tables are not in it; CONTROL: what stands beside them is" do
    support = names(domains: [Support])
    assert inspect(Support.Ticket) in support
    refute inspect(Support.AccountNote) in support

    assert names(resources: [CrossTenant, Metric]) == [inspect(Metric)]
  end

  test "what a person signs in with is in it" do
    assert inspect(Identity.Credential) in names(domains: [Identity])
  end

  test "a secret is listed, and not as something about a person: no erasure of a person concerns it" do
    webhook = kind([domains: [Primitives]], Primitives.Webhook)
    assert %{personal: false} = Enum.find(webhook.fields, &(&1.name == "signing_secret"))
    assert webhook.personal == []
    # CONTROL: the address of a person in the same map is
    assert %{personal: true} = Enum.find(kind([domains: [Identity]], Identity.User).fields, &(&1.name == "emails"))
  end

  test "a suite that is switched off stays in it, since its rows stay" do
    put(Samen.Suites, off: [:docs])
    listed = names(domains: [Docs, Crm])
    assert inspect(Docs.Doc) in listed
    assert inspect(Crm.Person) in listed
  end

  test "the CSV has a line for each field, quotes what it must, and holds no formula" do
    field = &%{name: &1, label: &2, description: &3, personal: &4}
    kinds = [%{resource: "X", label: "A \"kind\"", description: nil, personal: [], fields: [field.("a", "=1+1", "one, two", true), field.("b", "B", nil, false)]}]

    assert Organization.csv(kinds) ==
             ~s("record","field","name","personal","description"\r\n) <>
               ~s("A ""kind""","'=1+1","a","yes","one, two"\r\n) <>
               ~s("A ""kind""","B","b","no",""\r\n)
  end
end
