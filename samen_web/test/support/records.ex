defmodule Samen.WebTest.Records do
  @moduledoc """
  The samen_web test-support domain for the record screen (ADR-056): `Item`, shaped like the generated app's
  `Vertical.Record` (an organisation policy on every action and NO role rule, archivable, one vault-routed field,
  `keyset_sort: :inserted_at`), so the screen's own role gate and organisation filter are what the tests reach.
  Fresh `wrr` abbrev (`mix samen.abbrev.reserve --host samen_web --abbrev wrr --owner Samen.WebTest.Records.Item`).
  """
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(Samen.WebTest.Records.Item)
    resource(Samen.WebTest.Records.Loose)
    resource(Samen.WebTest.Records.Open)
  end
end

defmodule Samen.WebTest.Records.Item do
  @moduledoc "The record-screen fixture resource: the shape of a generated `Vertical.Record` (see the domain)."
  use Samen.Resource,
    otp_app: :samen_web,
    domain: Samen.WebTest.Records,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "wrr",
    archivable: true,
    keyset_sort: :inserted_at

  postgres do
    table("wrr_item")
    repo(Samen.WebTest.Repo)
  end

  attributes do
    attribute(:name, :string, public?: true)
  end

  pii do
    vault(:pii_sensitive)
    pii_attribute(:secret, :string, vault: :pii_sensitive)
    reveal(:reveal_wrr)
  end

  changes do
    # a tenant free-text column refuses a bare email shape (what makes an invalid create reachable from the screen)
    change({Samen.Pii.FreeTextScan, fields: [:name]})
  end

  preparations do
    prepare(Samen.Api.PiiResolution)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])

    action :reveal_wrr, :map do
      argument(:subject_id, :string, allow_nil?: false)
      run({Samen.Reveal.GrantProbe, label: :secret})
    end
  end

  policies do
    policy action_type([:read, :create, :update, :destroy]) do
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action(:reveal_wrr) do
      authorize_if(actor_present())
    end
  end
end

defmodule Samen.WebTest.Records.Loose do
  @moduledoc """
  A resource whose policy names the organisation on `:create` only and lets every read, update and destroy through:
  the one resource shape where the record screen's own organisation filter is the only thing between an acting
  organisation and another organisation's rows. Same columns as `Item` plus a custom bag, and no `PiiResolution` preparation on the resource: the screen's own resolution on the acting plane is what makes its vault field readable.
  """
  use Samen.Resource,
    otp_app: :samen_web,
    domain: Samen.WebTest.Records,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "wrl",
    archivable: true,
    keyset_sort: :inserted_at

  postgres do
    table("wrl_item")
    repo(Samen.WebTest.Repo)
  end

  attributes do
    attribute(:name, :string, public?: true)
    # the Tier-1 custom bag: the one column that can hold an organisation's own personal data in clear at rest
    attribute(:custom, :map, public?: true, default: %{})
  end

  pii do
    vault(:pii_sensitive)
    pii_attribute(:secret, :string, vault: :pii_sensitive)
    reveal(:reveal_wrl)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])

    action :reveal_wrl, :map do
      argument(:subject_id, :string, allow_nil?: false)
      run({Samen.Reveal.GrantProbe, label: :secret})
    end
  end

  policies do
    policy action_type(:create) do
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type([:read, :update, :destroy]) do
      authorize_if(always())
    end

    policy action(:reveal_wrl) do
      authorize_if(actor_present())
    end
  end
end

defmodule Samen.WebTest.Records.Open do
  @moduledoc """
  A resource with an authorizer whose policies never name the organisation (every action is let through): it has the
  `org_id` column and the `inserted_at` keyset sort, and nothing else that makes it an organisation-scoped resource, so
  the record screen must serve nothing for it. Same columns as `Item`.
  """
  use Samen.Resource,
    otp_app: :samen_web,
    domain: Samen.WebTest.Records,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "wro",
    keyset_sort: :inserted_at

  postgres do
    table("wro_item")
    repo(Samen.WebTest.Repo)
  end

  attributes do
    attribute(:name, :string, public?: true)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])
  end

  policies do
    policy action_type([:read, :create, :update, :destroy]) do
      authorize_if(always())
    end
  end
end
