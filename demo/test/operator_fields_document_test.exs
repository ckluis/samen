defmodule Demo.OperatorFieldsDocumentTest do
  @moduledoc """
  The OpenAPI document of a resource that is also written through the API (`Demo.Crm.Contact` is only read there): a read and a
  write body name an operator field only when it is declared `api: true`.
  """
  use ExUnit.Case, async: false

  @subject SamenCore.Support.VaultDerivedFixture.Subject

  defmodule Router do
    @moduledoc "Serves the one compiled resource: what the document asks a router for."
    def domains, do: [Demo.OperatorFieldsDocumentTest.Domain]
  end

  setup do
    before = Application.get_env(:samen_core, :operator_fields)
    fields = [club: [type: :text, not_personal: "a card level", api: true], limit: [type: :text, not_personal: "a commercial term"], tax_id: [type: :text, vault: :pii_tax_id]]
    Application.put_env(:samen_core, :operator_fields, %{inspect(@subject) => fields})

    Code.compile_string("""
    defmodule #{inspect(@subject)} do
      use Samen.Resource, otp_app: :demo, domain: nil, validate_domain_inclusion?: false,
        data_layer: AshPostgres.DataLayer, authorizers: [Ash.Policy.Authorizer], extensions: [AshJsonApi.Resource], abbrev: "vdu"

      postgres do
        table "vdu_subject"
        repo Demo.Repo
      end

      json_api do
        type "subject"
        derive_filter?(false)
        show_fields [:id, :label]

        routes do
          base "/subjects"
          index :read
          post :create
        end
      end

      attributes do
        attribute :label, :string, public?: true
      end

      actions do
        defaults [:read, create: :*, update: :*]
      end

      policies do
        policy always() do
          authorize_if Samen.Policy.OrgScope
        end
      end
    end

    defmodule Demo.OperatorFieldsDocumentTest.Domain do
      use Ash.Domain, validate_config_inclusion?: false, otp_app: :demo, extensions: [AshJsonApi.Domain]
      resources do
        resource #{inspect(@subject)}
      end
    end
    """)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, :operator_fields, before), else: Application.delete_env(:samen_core, :operator_fields)
      for module <- [@subject, Module.concat(Inspect, @subject), Demo.OperatorFieldsDocumentTest.Domain], step <- [:purge, :delete], do: apply(:code, step, [module])
    end)
  end

  test "a read and a write body of the document name the operator field declared `api: true` and no other" do
    names = [:x_club, :x_limit, :x_tax_id]
    assert Enum.sort(Enum.map(Samen.Info.operator_fields(@subject), & &1.name)) == names
    for action <- [:create, :update], do: assert(names -- Ash.Resource.Info.action(@subject, action).accept == [])

    document = Samen.Api.OpenApi.contract(__MODULE__.Router)
    record = document["components"]["schemas"]["subject"]
    body = get_in(document, ["paths", "/subjects", "post", "requestBody", "content", "application/vnd.api+json", "schema", "properties", "data"])
    for schema <- [record, body], do: assert(schema["properties"]["attributes"]["properties"] |> Map.keys() |> Enum.reject(&(&1 == "org_id")) |> Enum.sort() == ["label", "x_club"])
  end
end
