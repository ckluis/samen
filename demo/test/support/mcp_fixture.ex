defmodule Demo.McpFixture.BoomRead do
  @moduledoc "A manual read that fails with a reason carrying a detail canary (the control for 'the detail never reaches the client')."
  use Ash.Resource.ManualRead

  @detail "detail-canary-boom-7r6e5w"

  @doc "The detail the failure carries."
  def detail, do: @detail

  @impl true
  def read(_query, _data_layer_query, _opts, _context), do: {:error, @detail}
end

defmodule Demo.McpFixture.Domain do
  @moduledoc """
  Test-support domain for the generated MCP tools: one resource per shape the vocabulary must get right (a read whose
  input is outside the type table, a read that fails, a plain read as the control).
  """
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.McpFixture.Odd)
    resource(Demo.McpFixture.Failing)
    resource(Demo.McpFixture.Fine)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "mcpfx"
end

defmodule Demo.McpFixture.Odd do
  @moduledoc "A readable resource whose read takes a map argument: a type outside the closed table, so its tool is omitted."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpFixture.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("odd")

    routes do
      base("/odd")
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
      argument(:blob, :map, public?: true)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpFixture.Failing do
  @moduledoc "A readable resource whose read always fails."
  use Ash.Resource,
    domain: Demo.McpFixture.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("failing")

    routes do
      base("/failing")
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
      manual(Demo.McpFixture.BoomRead)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpFixture.Fine do
  @moduledoc "A plain readable resource with a string argument: the control that a representable tool is published."
  use Ash.Resource,
    primary_read_warning?: false,
    domain: Demo.McpFixture.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.HelpFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    show_fields([:id, :name])
    derive_filter?(false)
    type("fine")

    routes do
      base("/fine")
      index(:read)
      get(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    read :read do
      primary?(true)
      argument(:q, :string, public?: true)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.McpFixture.Router do
  @moduledoc "The JSON:API router over `Demo.McpFixture.Domain`."
  use AshJsonApi.Router, domains: [Demo.McpFixture.Domain], prefix: "/mx"
end

defmodule Demo.McpFixture.BrokenRouter do
  @moduledoc "A router one of whose domains is not a domain: its resources cannot be listed."
  @doc "The domains this router serves."
  def domains, do: [Demo.McpFixture.NotADomain]
end
