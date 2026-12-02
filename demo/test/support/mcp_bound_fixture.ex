defmodule Demo.McpBound.Domain do
  @moduledoc """
  Test-support domain for what a generated MCP read may cost. `Counted` and `Row` read real rows (the `ido_org` table,
  through column names the fixture maps) so a test can watch the repo's queries; `Owner` reaches `Row` through a has_one
  that matches several rows.
  """
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.McpBound.Counted)
    resource(Demo.McpBound.Row)
    resource(Demo.McpBound.Owner)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "mcpbd"
end

defmodule Demo.McpBound.Counted do
  @moduledoc "A list read whose pagination counts by default: a count query is the cost a tool must not pay."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpBound.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  postgres do
    table("ido_org")
    repo(Demo.Repo)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("counted")

    routes do
      base("/counted")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id, source: :ido_id)
    attribute(:name, :string, public?: true, source: :ido_name)
  end

  actions do
    read :read do
      primary?(true)
      pagination(keyset?: true, countable: :by_default, default_limit: 3)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpBound.Row do
  @moduledoc "The destination of `Owner.row`: rows of `ido_org` whose organization column names the owner."
  use Ash.Resource,
    domain: Demo.McpBound.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  postgres do
    table("ido_org")
    repo(Demo.Repo)
  end

  json_api do
    show_fields([:id, :name, :owner_id])
    derive_filter?(false)
    type("bound_row")

    routes do
      base("/bound_rows")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id, source: :ido_id)
    attribute(:name, :string, public?: true, source: :ido_name)
    attribute(:owner_id, :uuid, public?: true, source: :ido_org_id)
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

defmodule Demo.McpBound.Owner do
  @moduledoc "A resource with a to-one related route to `Row`; several rows name the same owner. It shares the data layer of `Row` (a per-parent limit is a lateral join)."
  use Ash.Resource,
    domain: Demo.McpBound.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  postgres do
    table("ido_org")
    repo(Demo.Repo)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("bound_owner")

    routes do
      base("/bound_owners")
      index(:read)
      related(:row, :read)
      relationship(:row, :read)
    end
  end

  attributes do
    uuid_primary_key(:id, source: :ido_id)
    attribute(:name, :string, public?: true, source: :ido_name)
  end

  relationships do
    has_one(:row, Demo.McpBound.Row, public?: true, destination_attribute: :owner_id, source_attribute: :id)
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

defmodule Demo.McpBound.Router do
  @moduledoc "The JSON:API router over `Demo.McpBound.Domain`."
  use AshJsonApi.Router, domains: [Demo.McpBound.Domain], prefix: "/mb"
end
