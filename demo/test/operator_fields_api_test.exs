defmodule Demo.OperatorFieldsApiTest do
  @moduledoc """
  An operator's field (`Samen.OperatorFields`) of a resource exposed over JSON:API is no part of the API.
  """
  use ExUnit.Case, async: false

  @subject SamenCore.Support.VaultDerivedFixture.Subject

  defmodule Router do
    @moduledoc "Serves the one compiled resource: what the document asks a router for."
    def domains, do: [Demo.OperatorFieldsApiTest.Domain]
  end

  setup do
    before = Application.get_env(:samen_core, :operator_fields)
    fields = [limit: [type: :text, not_personal: "a commercial term"], tax_id: [type: :text, vault: :pii_tax_id]]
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

    defmodule Demo.OperatorFieldsApiTest.Domain do
      use Ash.Domain, validate_config_inclusion?: false, otp_app: :demo, extensions: [AshJsonApi.Domain]
      resources do
        resource #{inspect(@subject)}
      end
    end
    """)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, :operator_fields, before), else: Application.delete_env(:samen_core, :operator_fields)
      for module <- [@subject, Module.concat(Inspect, @subject), Demo.OperatorFieldsApiTest.Domain], step <- [:purge, :delete], do: apply(:code, step, [module])
    end)
  end

  test "what the API, its help and MCP show has no operator field; the actions accept both" do
    names = [:x_limit, :x_tax_id]
    assert Enum.map(Samen.Info.operator_fields(@subject), & &1.name) == names
    for action <- [:create, :update], do: assert(names -- Ash.Resource.Info.action(@subject, action).accept == [])

    shown = Enum.map(Samen.Api.Help.shown_attributes(@subject), & &1.name)
    assert :label in shown
    assert shown -- names == shown

    document = Samen.Api.OpenApi.contract(__MODULE__.Router)
    record = document["components"]["schemas"]["subject"]["properties"]["attributes"]["properties"]
    body = get_in(document, ["paths", "/subjects", "post", "requestBody", "content", "application/vnd.api+json", "schema", "properties", "data"])
    assert Map.has_key?(record, "label") and Map.has_key?(body["properties"]["attributes"]["properties"], "label")
    refute Samen.Api.OpenApi.encode!(document) =~ "x_"
  end
end
