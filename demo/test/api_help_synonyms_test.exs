defmodule Demo.ApiHelpSynonymsTest do
  @moduledoc """
  `/api/help`, its MCP form and the field list the OpenAPI document reads leave a framework synonym out where a table of the app goes by
  it, with the same function as the dictionary and the verifier (`Samen.Catalog.Synonyms`).

  The two resources are compiled here under names the abbrev registry already holds for compile-only fixtures (see
  `SamenCore.Support.MeaningFixture`). The app's table is only in the host's domains, not behind the router: its name counts all the same.
  """
  use ExUnit.Case, async: false

  alias Samen.AI.Catalog
  alias Samen.Api.Help

  @invoice SamenCore.PiiRedPath.BadVault
  @bill SamenCore.PiiRedPath.UnclassifiedNonPii

  defmodule Router do
    @moduledoc "What `Samen.Api.Help` asks a router: its domains."
    def domains, do: [Demo.ApiHelpSynonymsTest.Billing]
  end

  setup do
    resource = fn module, abbrev, domain, framework, body ->
      Code.compile_string("""
      defmodule #{inspect(module)} do
        use Samen.Resource, otp_app: :demo, domain: #{inspect(domain)}, validate_domain_inclusion?: false,
          data_layer: AshPostgres.DataLayer, extensions: #{if framework, do: "[AshJsonApi.Resource]", else: "[]"}, authorizers: [Ash.Policy.Authorizer], abbrev: "#{abbrev}", framework: #{framework}

        postgres do
          table "#{abbrev}_thing"
          repo Demo.Repo
        end

        actions do
          defaults [:read]
        end

        policies do
          policy always() do
            authorize_if always()
          end
        end

        #{body}
      end
      """)
    end

    domain = fn module, resource ->
      Code.compile_string("""
      defmodule #{inspect(module)} do
        use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

        resources do
          resource #{inspect(resource)}
        end
      end
      """)
    end

    billing = __MODULE__.Billing
    own = __MODULE__.Own

    resource.(@invoice, "piv", billing, true, """
    meaning do
      label "Invoice"
      synonyms ["bill", "claim"]
      field :total, synonyms: ["bill", "sum due"]
    end

    attributes do
      attribute :total, :integer, public?: true
    end

    json_api do
      type "invoice"
      derive_filter? false
      derive_sort? false
      show_fields [:total]

      routes do
        base "/invoices"
        index :read
      end
    end
    """)

    resource.(@bill, "piu", own, false, ~s(meaning do\n label "Bill"\nend))
    domain.(billing, @invoice)
    domain.(own, @bill)

    before = Application.get_env(:samen_core, :host_domains)

    on_exit(fn ->
      Application.put_env(:samen_core, :host_domains, before)

      for module <- [@invoice, @bill, billing, own], module <- [module, Module.concat(Inspect, module)] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    {:ok, billing: billing, own: own}
  end

  defp everywhere(domains) do
    Application.put_env(:samen_core, :host_domains, domains)
    actor = %{id: "a", org_id: Ash.UUID.generate(), role: :member}

    [indexed] = Help.index(actor, Router)["resources"]
    {:ok, detail} = Help.resource(actor, Router, "invoice")
    {:ok, mcp} = Help.resource(actor, Router, "invoice", delivery: :mcp)
    listed = for entry <- Help.declared(Router), do: Help.field_entries(entry, nil, Help.app_names(Router))
    dict = Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == "piv_thing"))

    total = fn fields -> Enum.find(fields, &((&1["name"] || &1["logical_name"]) == "total"))["synonyms"] end

    %{
      tables: Enum.uniq([indexed["synonyms"], detail["synonyms"], mcp["synonyms"], dict["synonyms"]]),
      fields: Enum.uniq([total.(detail["fields"]), total.(mcp["fields"]), total.(hd(listed)), total.(dict["fields"])])
    }
  end

  test "RED: the help, its MCP form, the field list and the dictionary leave out a word that names the app's table; CONTROL: without that table they all say it",
       %{billing: billing, own: own} do
    assert everywhere([billing, own]) == %{tables: [["claim"]], fields: [["sum due"]]}
    assert everywhere([billing]) == %{tables: [["bill", "claim"]], fields: [["bill", "sum due"]]}
  end
end
