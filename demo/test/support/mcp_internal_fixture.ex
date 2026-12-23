defmodule Demo.McpInternal.Ext do
  @moduledoc "The `samen` section with its `internal` option, so a fixture can declare itself framework-internal."
  use Spark.Dsl.Extension,
    sections: [%Spark.Dsl.Section{name: :samen, schema: [internal: [type: :boolean, default: false]]}]
end

defmodule Demo.McpInternal.Domain do
  @moduledoc "A JSON:API over a framework-internal resource, a resource related to it, and an ordinary one."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.McpInternal.Ledger)
    resource(Demo.McpInternal.Holder)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "mcpint"
end

defmodule Demo.McpInternal.Ledger do
  @moduledoc "Framework-internal, and routed."
  use Ash.Resource,
    domain: Demo.McpInternal.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, Demo.McpInternal.Ext, AshJsonApi.Resource]

  samen do
    internal(true)
  end

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("ledger")

    routes do
      base("/ledgers")
      index(:read)
      get(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:holder_id, :uuid, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpInternal.Holder do
  @moduledoc "An ordinary resource with a related route to the internal one: the control and the way round."
  use Ash.Resource,
    domain: Demo.McpInternal.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("holder")

    routes do
      base("/holders")
      index(:read)
      related(:ledgers, :read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  relationships do
    has_many(:ledgers, Demo.McpInternal.Ledger, destination_attribute: :holder_id, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpInternal.Router do
  @moduledoc "The router over the internal fixture domain."
  use AshJsonApi.Router, domains: [Demo.McpInternal.Domain]
end
