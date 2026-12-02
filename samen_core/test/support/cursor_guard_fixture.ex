defmodule SamenCore.Support.CursorGuardFixture.Domain do
  @moduledoc "Test-support domain behind `SamenCore.Support.CursorGuardFixture.Item`."
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(SamenCore.Support.CursorGuardFixture.Item)
  end
end

defmodule SamenCore.Support.CursorGuardFixture.Item do
  @moduledoc """
  A resource read with keyset pagination that carries `Samen.Api.CursorGuard` as a read preparation: a stored attribute
  `label` and a calculation `shown` that derives from it.
  """
  use Ash.Resource,
    domain: SamenCore.Support.CursorGuardFixture.Domain,
    data_layer: Ash.DataLayer.Ets

  ets do
    private?(false)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end

  calculations do
    calculate(:shown, :string, expr(label), public?: true)
  end

  preparations do
    prepare(Samen.Api.CursorGuard)
  end

  actions do
    read :read do
      primary?(true)
      pagination(keyset?: true, default_limit: 50, max_page_size: 200, required?: false)
    end

    create :create do
      accept([:label])
      primary?(true)
    end
  end
end
