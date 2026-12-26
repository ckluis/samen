defmodule Driftwood.FreightCatalogBehaviourTest do
  @moduledoc """
  Catalog text of driftwood's own tables, pinned to behaviour: the sentences come from the live catalog and, next to them, the real
  action runs. Every RED step pairs with a CONTROL.
  """
  use Driftwood.ApiCase, async: false

  require Ash.Query

  alias Driftwood.Freight.{ApiKey, DispatchEvent, Driver, Settlement}
  alias Samen.AI.Catalog

  defp table(resource) do
    name = AshPostgres.DataLayer.Info.table(resource)
    Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))
  end

  defp field(resource, name), do: Enum.find(table(resource)["fields"], &(&1["logical_name"] == name))
  defp said(resource, name), do: field(resource, name)["description"]
  defp actor(org, role \\ :member), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}

  defp create(resource, org, attrs, action \\ :create),
    do: resource |> Ash.Changeset.for_create(action, Map.put(attrs, :org_id, org), actor: actor(org)) |> Ash.create()

  defp driver!(org, attrs) do
    base = %{
      full_name: %{first: "Pat", last: "Hauler"},
      cdl_number: "D1234567",
      cdl_expiry: Date.to_iso8601(Date.add(Date.utc_today(), 30)),
      medical_card_expiry: Date.add(Date.utc_today(), 30)
    }

    {:ok, driver} = create(Driver, org, Map.merge(base, attrs))
    driver
  end

  defp dispatch(org, driver) do
    {:ok, load} = create(Samen.Scopes.Crm.Opportunity, org, %{name: "Chicago to Dallas"})
    DispatchEvent |> Ash.Changeset.for_create(:dispatch, %{driver_id: driver.id, load_id: load.id}, actor: actor(org)) |> Ash.create()
  end

  test "every table of driftwood is described" do
    assert length(Catalog.schema()["tables"]) > 80
    assert Enum.filter(Catalog.schema()["tables"], &(&1["description"] in [nil, ""])) == []
  end

  test "the last day of a licence and of a medical card counts; the day after refuses a dispatch" do
    assert said(Driver, "cdl_expiry") =~ "A dispatch is refused after that day, or when it is empty or not a date."
    assert said(Driver, "medical_card_expiry") =~ "A dispatch is refused after that day or when it is empty."
    org = mk_org()
    today = Date.utc_today()
    yesterday = Date.add(today, -1)

    for bad <- [%{cdl_expiry: Date.to_iso8601(yesterday)}, %{cdl_expiry: nil}, %{cdl_expiry: "next May"}, %{medical_card_expiry: yesterday}, %{medical_card_expiry: nil}] do
      assert {:error, refused} = dispatch(org, driver!(org, bad)), inspect(bad)
      assert Exception.message(refused) =~ ~r/cdl|medical_card/, inspect(bad)
    end

    # CONTROL: on the last day itself both are valid
    assert {:ok, %{status: :dispatched}} = dispatch(org, driver!(org, %{cdl_expiry: Date.to_iso8601(today), medical_card_expiry: today}))
  end

  test "out_of_service and terminated refuse a dispatch, on_load does not" do
    assert said(Driver, "status") =~ "A dispatch is refused for out_of_service and terminated; on_load is set by people and stops nothing."
    org = mk_org()
    for status <- [:out_of_service, :terminated], do: assert({:error, _} = dispatch(org, driver!(org, %{status: status})))

    driver = driver!(org, %{status: :on_load})
    assert {:ok, _} = dispatch(org, driver)
    assert Ash.get!(Driver, driver.id, actor: actor(org)).status == :on_load
  end

  defp paid(org, attrs) do
    {:ok, settlement} = create(Settlement, org, attrs)

    Samen.Context.reshaped_query(Driftwood.Context, Settlement)
    |> Ash.Query.filter(id == ^settlement.id)
    |> Ash.read_one!(actor: actor(org))
    |> Map.fetch!(:calculations)
    |> Map.new(fn {k, v} -> {k, if(is_struct(v, Decimal), do: Decimal.to_integer(Decimal.round(v, 0)), else: v)} end)
  end

  test "surcharges count toward the gross amount, the fee is taken of it and rounded down, advances and claims come off" do
    for name <- ~w(fuel_surcharge_cents accessorial_cents), do: assert(said(Settlement, name) =~ "it counts toward the gross amount")
    assert said(Settlement, "factoring_rate_bps") =~ "Share of the gross amount kept as the factoring fee, where 100 is one percent; the fee is rounded down to a cent."
    assert field(Settlement, "factoring_rate_bps")["units"] == "basis points"
    assert field(Settlement, "linehaul_cents")["units"] == "cents"
    org = mk_org()

    row = paid(org, %{linehaul_cents: 10_000, fuel_surcharge_cents: 500, accessorial_cents: 99, advances_cents: 1_000, claim_deduction_cents: 200, factoring_rate_bps: 300})
    assert row.gross_cents == 10_599
    # 3 % of 105.99 is 3.1797
    assert row.factoring_fee_cents == 317
    assert row.net_payable_cents == 10_599 - 317 - 1_000 - 200
  end

  test "a key: a digest only, revoked for good, and with no end of its own" do
    assert said(ApiKey, "token_digest") =~ "the key itself is stored nowhere"
    assert said(ApiKey, "revoked_at") =~ "A revoked key stays refused; the key has no date it ends by itself."
    assert table(ApiKey)["description"] =~ "Creating and revoking one needs the admin role, and it cannot be changed"
    org = mk_org()
    {admin_id, _} = mk_minter(org, :admin)
    admin = %{actor(org, :admin) | id: admin_id}

    build = fn actor ->
      ApiKey
      |> Ash.Changeset.for_create(:create, %{org_id: org, minter_role: :member, scopes: %{"all" => ["read"]}}, actor: actor)
      |> Ash.Changeset.force_change_attribute(:token_digest, "d-#{System.unique_integer([:positive])}")
      |> Ash.create()
    end

    # RED: a member of the organization; CONTROL: an admin of it
    {member_id, _} = mk_minter(org, :member)
    assert {:error, %Ash.Error.Forbidden{}} = build.(%{actor(org) | id: member_id})
    assert {:ok, key} = build.(admin)
    assert {:ok, revoked} = key |> Ash.Changeset.for_update(:revoke, %{}, actor: admin) |> Ash.update()
    assert revoked.revoked_at
    assert Enum.map(Ash.Resource.Info.actions(ApiKey), & &1.name) |> Enum.sort() == [:create, :destroy, :read, :revoke]
    refute Ash.Resource.Info.attribute(ApiKey, :expires_at)
  end

  test "the lanes and the plans belong to no organization, and a number of too few brokerages is withheld" do
    alias Driftwood.Aggregate.MrrByTier
    assert said(MrrByTier, "org_id") == "Always empty: the row counts over all organizations, so it belongs to none."
    assert said(MrrByTier, "mrr_cents") =~ "It is withheld when the count of organizations behind it is below the privacy floor."
    assert table(MrrByTier)["description"] =~ "Read by the operator's token-blind aggregate actor only."
    assert said(Driftwood.Aggregate.LoadVolumeByLane, "lane") =~ "unknown for loads without one"

    for {tier, count} <- [{"rare", 1}, {"common", 50}] do
      Driftwood.Repo.query!(
        "INSERT INTO dtq_mrr_by_tier (dtq_id, dtq_tier, dtq_tenant_count, dtq_mrr_cents, dtq_refreshed_at) VALUES (gen_random_uuid(), $1, $2, 700, now())",
        [tier, count]
      )
    end

    {:ok, rows} = Samen.Aggregate.read_all(MrrByTier)
    by = Map.new(rows, &{&1.tier, &1})
    assert %Samen.Aggregate.Suppressed{} = by["rare"].mrr_cents
    assert by["common"].mrr_cents == 700
    assert by["common"].org_id == nil

    # RED: a person of an organization, its owner included, reads none
    assert match?({:error, _}, Ash.read(MrrByTier, actor: actor(mk_org(), :owner))) or Ash.read!(MrrByTier, actor: actor(mk_org(), :owner)) == []

    # a load without a lane
    org = mk_org()
    {:ok, _} = create(Samen.Scopes.Crm.Opportunity, org, %{name: "Load"})
    {:ok, _} = Driftwood.Aggregate.Rebuild.run()
    assert %{rows: [["unknown"]]} = Driftwood.Repo.query!("SELECT dag_lane FROM dag_load_volume_by_lane")

    # the scheduled job counts too, next to the framework's own schedule
    Driftwood.Repo.query!("DELETE FROM dag_load_volume_by_lane")
    assert :ok = Driftwood.Jobs.AggregateWorker.perform(%Oban.Job{})
    assert %{rows: [["unknown"]]} = Driftwood.Repo.query!("SELECT dag_lane FROM dag_load_volume_by_lane")
  end

  test "a lane, a plan tier and a brokerage that add up to more than 21.4 million dollars are counted in full" do
    org = mk_org()
    for n <- 1..3, do: {:ok, _} = create(Samen.Scopes.Crm.Opportunity, org, %{name: "Load #{n}", value: Samen.Type.Money.from_cents(2_000_000_000, :USD)})
    {:ok, company} = create(Samen.Scopes.Crm.Company, org, %{name: "Carrier"})
    Driftwood.Repo.query!("UPDATE fcm_company SET fcm_custom = $2 WHERE fcm_id = $1", [Ecto.UUID.dump!(company.id), %{"plan_tier" => "large", "mrr_cents" => "3000000000"}])

    {:ok, _} = Driftwood.Aggregate.Rebuild.run()
    assert %{rows: [[6_000_000_000]]} = Driftwood.Repo.query!("SELECT dag_gross_cents FROM dag_load_volume_by_lane")
    assert %{rows: [[3_000_000_000]]} = Driftwood.Repo.query!("SELECT dtq_mrr_cents FROM dtq_mrr_by_tier WHERE dtq_tier = 'large'")
    {:ok, _} = Driftwood.BrokerRollup.run(org)
    assert %{rows: [[6_000_000_000]]} = Driftwood.Repo.query!("SELECT dbs_gross_cents FROM dbs_broker_summary WHERE dbs_status <> '__settlements__'")
  end

  test "the cross-tenant counts are scheduled with the framework's own jobs" do
    opts = [repo: Driftwood.Repo, plugins: [Oban.Plugins.Pruner]] |> Driftwood.Jobs.AggregateWorker.schedule() |> Samen.Jobs.install_defaults()
    assert [{_, cron}] = Enum.filter(opts[:plugins], &match?({Oban.Plugins.Cron, _}, &1))
    scheduled = Enum.map(cron[:crontab], &elem(&1, 1))
    assert Driftwood.Jobs.AggregateWorker in scheduled
    assert Samen.Jobs.default_crontab() -- cron[:crontab] == []
    assert Oban.Plugins.Pruner in opts[:plugins]
    assert Driftwood.Jobs.AggregateWorker.schedule(plugins: false) == [plugins: false]
  end
end
