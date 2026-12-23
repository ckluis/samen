defmodule Demo.CursorFixture.Domain do
  @moduledoc "Test-support domain behind `Demo.CursorFixture.Item`."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.CursorFixture.Item)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "cursorfx"
end

defmodule Demo.CursorFixture.Item do
  @moduledoc """
  A JSON:API resource, read with keyset pagination, with a stored attribute `label` and a calculation `shown` that
  derives from it. A page sorted by `label` has cursors made of stored values; a page sorted by `shown` has a derived
  value in its cursors.
  """
  use Ash.Resource,
    domain: Demo.CursorFixture.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [Demo.ScopeFixture.Ext, AshJsonApi.Resource]

  ets do
    private?(false)
  end

  json_api do
    derive_filter?(false)
    type("cursor_item")
    show_fields([:id, :label, :shown])

    routes do
      base("/cursor_items")
      index(:read)
      index(:by_label, route: "/by_label")
      index(:by_filter, route: "/by_filter")
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end

  calculations do
    calculate(:shown, :string, expr(label), public?: true)
  end

  actions do
    read :read do
      primary?(true)
      pagination(keyset?: true, default_limit: 50, max_page_size: 200, required?: false)
    end

    # A filter a host offers explicitly: an action argument, accepted as a query parameter by the route.
    read :by_label do
      argument(:label, :string, allow_nil?: false)
      filter(expr(label == ^arg(:label)))
      pagination(keyset?: true, default_limit: 50, max_page_size: 200, required?: false)
    end

    # An action that takes an argument of that name: `?filter[label]=...` is this route's own parameter.
    read :by_filter do
      argument(:filter, :map, allow_nil?: false)
      prepare(fn query, _context -> Ash.Query.filter_input(query, %{label: query.arguments.filter["label"]}) end)
      pagination(keyset?: true, default_limit: 50, max_page_size: 200, required?: false)
    end

    create :create do
      accept([:label])
      primary?(true)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.CursorFixture.Router do
  @moduledoc "The JSON:API router over `Demo.CursorFixture.Domain`."
  use AshJsonApi.Router, domains: [Demo.CursorFixture.Domain], prefix: "/cursorfx"
end

defmodule Demo.CursorFixture.EndpointA do
  @moduledoc "A second API endpoint, beside `Demo.CursorFixture.EndpointB`: two endpoints mount the ErrorHints plug in one build."
  use Plug.Builder
  plug(Samen.Api.Help.ErrorHints, router: Demo.CursorFixture.Router)
  plug(Samen.Api.UnsupportedFilter, router: Demo.CursorFixture.Router)
  plug(Demo.CursorFixture.Router)
end

defmodule Demo.CursorFixture.EndpointB do
  @moduledoc "The other endpoint of the pair: both compile together with the same plug, and neither defines anything."
  use Plug.Builder
  plug(Samen.Api.Help.ErrorHints, router: Demo.CursorFixture.Router)
  plug(Samen.Api.UnsupportedFilter, router: Demo.CursorFixture.Router)
  plug(Demo.CursorFixture.Router)
end
