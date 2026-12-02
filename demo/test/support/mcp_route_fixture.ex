defmodule Demo.McpRoute.SetsLimit do
  @moduledoc """
  A custom read preparation that sets its own limit only when the read has an actor: a query built without one (the
  vocabulary's probe) shows no limit, so only the call itself can see it.
  """
  use Ash.Resource.Preparation

  @impl true
  def prepare(query, _opts, %{actor: nil}), do: query
  def prepare(query, _opts, _context), do: Ash.Query.limit(query, 2)
end

defmodule Demo.McpRoute.Domain do
  @moduledoc """
  Test-support domain for the generated MCP call path: one resource per shape a tool must get right (a related route to
  a destination with no JSON:API type, one whose destination policy raises, an action that pages itself, values that are
  not plain JSON, a tenant attribute). `Demo.McpRoute.Untyped` is in the domain but carries no JSON:API extension.
  """
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.McpRoute.Untyped)
    resource(Demo.McpRoute.Part)
    resource(Demo.McpRoute.Raised)
    resource(Demo.McpRoute.Hub)
    resource(Demo.McpRoute.Ticket)
    resource(Demo.McpRoute.Counting)
    resource(Demo.McpRoute.Dated)
    resource(Demo.McpRoute.Paged)
    resource(Demo.McpRoute.Capped)
    resource(Demo.McpRoute.Limited)
    resource(Demo.McpRoute.Sneaky)
    resource(Demo.McpRoute.Wire)
    resource(Demo.McpRoute.Opaque)
    resource(Demo.McpRoute.Guarded)
    resource(Demo.McpRoute.Collide)
    resource(Demo.McpRoute.Dashed)
    resource(Demo.McpRoute.Longname)
    resource(Demo.McpRoute.Twice)
    resource(Demo.McpRoute.Tenanted)
    resource(Demo.McpRoute.OtherTenant)
    resource(Demo.McpRoute.ContextTenant)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "mcprt"
end

defmodule Demo.McpRoute.Untyped do
  @moduledoc "A readable destination that is NOT served over the JSON:API (no type): its read policy allows everyone."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  ets do
    private?(false)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:hub_id, :uuid, public?: true)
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

defmodule Demo.McpRoute.Part do
  @moduledoc "A typed destination any caller of the family may read (the control for the related routes of `Hub`)."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name, :hub_id])
    derive_filter?(false)
    type("part")

    routes do
      base("/parts")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:hub_id, :uuid, public?: true)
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

defmodule Demo.McpRoute.Raised do
  @moduledoc "A typed destination whose read policy raises: help cannot answer, so it hides every route reaching it."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name, :hub_id])
    derive_filter?(false)
    type("raised")

    routes do
      base("/raised")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:hub_id, :uuid, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy action_type(:read) do
      authorize_if(Demo.HelpFixture.Raises)
    end
  end
end

defmodule Demo.McpRoute.Hub do
  @moduledoc "A resource with related and relationship routes to an untyped destination, a raising one and a plain one."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("hub")

    routes do
      base("/hubs")
      index(:read)
      get(:read)
      related(:untyped_things, :read)
      relationship(:untyped_things, :read)
      related(:raised_things, :read)
      related(:parts, :read)
      relationship(:parts, :read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  relationships do
    has_many(:untyped_things, Demo.McpRoute.Untyped, public?: true, destination_attribute: :hub_id)
    has_many(:raised_things, Demo.McpRoute.Raised, public?: true, destination_attribute: :hub_id)
    has_many(:parts, Demo.McpRoute.Part, public?: true, destination_attribute: :hub_id)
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

defmodule Demo.McpRoute.Ticket do
  @moduledoc """
  A resource with a related and a relationship route to `Demo.Crm.Contact`, a real resource with vault-routed fields and
  an organization scope: the destination path of a generated tool is exercised against PII.
  """
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("ticket")

    routes do
      base("/tickets")
      index(:read)
      get(:read)
      related(:contact, :read)
      relationship(:contact, :read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  relationships do
    belongs_to :contact, Demo.Crm.Contact do
      public?(true)
      attribute_type(:uuid)
    end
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

defmodule Demo.McpRoute.Counting do
  @moduledoc "A readable resource whose policy counts its evaluations: the survey of help evaluates it once per call."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("counting")

    routes do
      base("/counting")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy action_type(:read) do
      authorize_if(Demo.HelpFixture.Counted)
    end
  end
end

defmodule Demo.McpRoute.Dated do
  @moduledoc "A read with a date and a decimal argument: Ash, not the schema, refuses a malformed value."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("dated")

    routes do
      base("/dated")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      argument(:on, :date, public?: true)
      argument(:amount, :decimal, public?: true)
      argument(:tags, {:array, :string}, public?: true)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Paged do
  @moduledoc "A read whose pagination is required (a read without a page option is refused by Ash)."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("paged")

    routes do
      base("/paged")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      pagination(keyset?: true, required?: true, default_limit: 3)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Capped do
  @moduledoc "A read whose largest page (3) is smaller than its default limit (5)."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("capped")

    routes do
      base("/capped")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      pagination(offset?: true, required?: false, default_limit: 5, max_page_size: 3)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Limited do
  @moduledoc "A read that builds its own limit and sort: it cannot be paged by a cursor without serving other rows."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("limited")

    routes do
      base("/limited")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      prepare(build(limit: 2, sort: [name: :desc]))
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Sneaky do
  @moduledoc "A read whose custom preparation sets a limit only for a read with an actor (invisible to the vocabulary, seen by the call)."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("sneaky")

    routes do
      base("/sneaky")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      prepare(Demo.McpRoute.SetsLimit)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Wire do
  @moduledoc "A resource whose shown attributes are not all plain strings: a case-insensitive string, a date, a datetime, a decimal, an atom, a list."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :ci, :on, :at, :amount, :kind, :tags, :note])
    derive_filter?(false)
    type("wire")

    routes do
      base("/wire")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:ci, :ci_string, public?: true)
    attribute(:on, :date, public?: true)
    attribute(:at, :utc_datetime, public?: true)
    attribute(:amount, :decimal, public?: true)
    attribute(:kind, :atom, public?: true, constraints: [one_of: [:alpha, :beta]])
    attribute(:tags, {:array, :string}, public?: true)
    attribute(:note, :string, public?: true)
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

defmodule Demo.McpRoute.Opaque do
  @moduledoc "A resource with a shown attribute of a type no JSON value comes from (`:term`): its tool cannot be represented."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :blob])
    derive_filter?(false)
    type("opaque")

    routes do
      base("/opaque")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:blob, :term, public?: true)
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

defmodule Demo.McpRoute.Guarded do
  @moduledoc "A shown attribute only an owner may read (a field policy): any other caller gets a forbidden field, not a value."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name, :owner_note])
    derive_filter?(false)
    type("guarded")

    routes do
      base("/guarded")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:owner_note, :string, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end

  field_policies do
    field_policy :owner_note do
      authorize_if(actor_attribute_equals(:role, :owner))
    end

    field_policy :* do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Collide do
  @moduledoc "A list read with an argument named `limit`: it would be replaced by the page property, so the tool is not representable."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("collide")

    routes do
      base("/collide")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      argument(:limit, :integer, public?: true)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Dashed do
  @moduledoc "A resource whose JSON:API type is not a valid tool name part (`line-item`)."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("line-item")

    routes do
      base("/line-items")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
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

defmodule Demo.McpRoute.Longname do
  @moduledoc "A resource whose JSON:API type makes a tool name longer than 64 characters."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("this_type_is_far_too_long_to_make_a_tool_name_within_sixty_four_characters")

    routes do
      base("/long")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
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

defmodule Demo.McpRoute.Twice do
  @moduledoc "Two index routes: their base names collide and are told apart by the action."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("twice")

    routes do
      base("/twice")
      index(:read)
      index(:recent, route: "/recent")
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    defaults([:read])

    read :recent do
      filter(expr(name == "recent"))
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpRoute.Tenanted do
  @moduledoc "A resource with attribute multitenancy on `org_id`, global so a read without a tenant would see every org."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name, :org_id])
    derive_filter?(false)
    type("tenanted")

    routes do
      base("/tenanted")
      index(:read)
    end
  end

  multitenancy do
    strategy(:attribute)
    attribute(:org_id)
    global?(true)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:org_id, :uuid, public?: true)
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

defmodule Demo.McpRoute.OtherTenant do
  @moduledoc "Attribute multitenancy on an attribute that is not the organization: no tenant to pass, so not representable."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name, :site_id])
    derive_filter?(false)
    type("other_tenant")

    routes do
      base("/other_tenant")
      index(:read)
    end
  end

  multitenancy do
    strategy(:attribute)
    attribute(:site_id)
    global?(true)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:site_id, :uuid, public?: true)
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

defmodule Demo.McpRoute.ContextTenant do
  @moduledoc "Context multitenancy: the tenant is not an organization id the actor carries, so not representable."
  use Ash.Resource,
    domain: Demo.McpRoute.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("context_tenant")

    routes do
      base("/context_tenant")
      index(:read)
    end
  end

  multitenancy do
    strategy(:context)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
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

defmodule Demo.McpRoute.Router do
  @moduledoc "The JSON:API router over `Demo.McpRoute.Domain`."
  use AshJsonApi.Router, domains: [Demo.McpRoute.Domain], prefix: "/mr"
end

defmodule Demo.McpToken.Domain do
  @moduledoc "A domain whose one resource has a string primary key (an id can carry what looks like a vault token)."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.McpToken.Coded)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "mcptk"
end

defmodule Demo.McpToken.Coded do
  @moduledoc "A readable resource keyed by a string: an id that looks like a vault token cannot be masked, so the seal refuses the page."
  use Ash.Resource,
    domain: Demo.McpToken.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:code])
    derive_filter?(false)
    type("coded")

    routes do
      base("/coded")
      index(:read)
    end
  end

  attributes do
    attribute(:code, :string, primary_key?: true, allow_nil?: false, public?: true)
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

defmodule Demo.McpToken.Router do
  @moduledoc "The JSON:API router over `Demo.McpToken.Domain`."
  use AshJsonApi.Router, domains: [Demo.McpToken.Domain], prefix: "/mt"
end

defmodule Demo.McpText.Domain do
  @moduledoc "A domain whose one resource has an action argument whose description carries what looks like a vault token."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.McpText.Described)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "mctx"
end

defmodule Demo.McpText.Described do
  @moduledoc "A read whose argument description is token-shaped: the tool list that would publish it is refused whole."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpText.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("described")

    routes do
      base("/described")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      argument(:q, :string, public?: true, description: "Match this, e.g. vt_0123456789abcdef0123456789abcdef")
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpText.Router do
  @moduledoc "The JSON:API router over `Demo.McpText.Domain`."
  use AshJsonApi.Router, domains: [Demo.McpText.Domain], prefix: "/mx2"
end
