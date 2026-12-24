defmodule Demo.OperatorFieldsApiTest do
  @moduledoc """
  An operator's field (`Samen.OperatorFields`) of a resource exposed over JSON:API is no part of the API.
  """
  use ExUnit.Case, async: false

  @subject SamenCore.Support.VaultDerivedFixture.Subject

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
    """)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, :operator_fields, before), else: Application.delete_env(:samen_core, :operator_fields)
      for module <- [@subject, Module.concat(Inspect, @subject)], step <- [:purge, :delete], do: apply(:code, step, [module])
    end)
  end

  test "what the API, its help and MCP show has no operator field; the actions accept both" do
    names = [:x_limit, :x_tax_id]
    assert Enum.map(Samen.Info.operator_fields(@subject), & &1.name) == names
    for action <- [:create, :update], do: assert(names -- Ash.Resource.Info.action(@subject, action).accept == [])

    shown = Enum.map(Samen.Api.Help.shown_attributes(@subject), & &1.name)
    assert :label in shown
    assert shown -- names == shown
  end
end
