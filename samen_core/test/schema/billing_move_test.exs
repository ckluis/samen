defmodule Samen.Schema.BillingMoveTest do
  @moduledoc """
  An app that had Billing twice, for its organisations and for its operator, moves both into the framework's suite (`Samen.Schema.V04`,
  ADR-058). The suite under test is `SamenCore.Support.MovedSuites.Billing`: `PawChart.Billing` stays, `PawChart.Operator` moves in (`test/support/old_app_mounts.ex`). The
  rows are written by the modules the app has before the move, and read by the framework's afterwards.

  Three things must hold: an organisation never sees what the operator holds about it, the operator sees an organisation's customer
  masked, and what the operator earns and what an organisation may use are the same before, after and on the way back.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  require Ash.Query

  alias Samen.Billing.{ManualEntry, MovementContinuity, Platform, PlatformMirror}
  alias Samen.Schema.{AccountLink, AdoptionError, Introspect}
  alias Samen.SchemaScratch, as: Scratch
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.Billing, as: Suite
  alias SamenCore.TestRepo

  @old_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @v1 20_300_901_000_000
  @v2 20_300_902_000_000
  @operator "99999999-9999-4999-8999-999999999999"
  @org "11111111-1111-4111-8111-111111111111"
  @other "22222222-2222-4222-8222-222222222222"
  @former %{namespace: PawChart.Operator, repo: SamenCore.TestRepo, otp_app: :samen_core}
  @suite %{@former | namespace: Suite}

  # V04, for the suite compiled with the old app's names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V04}

    @suites [billing: SamenCore.Support.MovedSuites.Billing]

    defdelegate create_sql(group), to: V04
    defdelegate indexes(group), to: V04
    defdelegate shape(group), to: V04

    def suites, do: @suites
    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def meta, do: V04.meta()
    def up(ctx), do: V04.up(ctx, @suites, __MODULE__)
    def down(ctx), do: V04.down(ctx, @suites)

    @doc "The tables of `prefixes` as a deployed app has them, without the indexes the step may build."
    def build!(prefixes, repo) do
      for sql <- V04.create_sql(:billing), do: repo.query!(SuiteMove.render(sql, prefixes))

      for index <- V04.indexes(:billing), not index.late? do
        columns = Enum.map_join(index.columns, ", ", &SuiteMove.render(&1, prefixes))
        repo.query!("CREATE UNIQUE INDEX #{SuiteMove.render(index.name, prefixes)} ON #{SuiteMove.render(index.table, prefixes)} (#{columns})")
      end
    end
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.BillingMoveTest.Step]
  end

  defmodule One do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule CustomFields do
    use Samen.Migration
    def up, do: create_tnt_field_table()
    def down, do: drop(table(:tnt_field))
  end

  setup_all do
    Scratch.start_all!("billing")
    :ok
  end

  setup do
    before = Application.get_env(:samen_core, :operator_org_id)
    Application.put_env(:samen_core, :operator_org_id, @operator)
    dynamic = TestRepo.get_dynamic_repo()

    on_exit(fn ->
      TestRepo.put_dynamic_repo(dynamic)
      if before, do: Application.put_env(:samen_core, :operator_org_id, before), else: Application.delete_env(:samen_core, :operator_org_id)
    end)

    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @old_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), [{@v1, One}])
    Scratch.migrate(repo(), [{@v1 - 1, CustomFields}])
    q("CREATE TYPE money_with_currency AS (currency_code VARCHAR, amount NUMERIC)")
    Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(repo(), Date.utc_today(), 1)
    # the resources are compiled on the test repo: here it is the scratch database
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    MovedSuites.run!([PawChart.Billing, PawChart.Operator])
    entry = Suite.__samen_suite__()
    Step.build!(entry.prefixes, repo())
    Step.build!(entry.merged_prefixes, repo())
    # step 15 adds the items of a subscription; an app with Billing of its own added them itself before it moves
    for prefixes <- [entry.prefixes, entry.merged_prefixes], abbrev = prefixes.subscription, do: q("ALTER TABLE #{abbrev}_subscription ADD COLUMN #{abbrev}_subscription_items JSONB")
    Scratch.fingerprints!()
    books()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp make!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
  defp read!(resource, org), do: resource |> Ash.Query.filter(org_id == ^org) |> Ash.read!(authorize?: false)

  defp move do
    MovedSuites.run!([Suite])
    Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  end

  defp back, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}], :down, to_exclusive: @v1)

  # every billing row and custom field there is, except what a custom field's row says of its own making
  defp everything do
    tables = for table <- Enum.sort(Introspect.table_names(repo())), String.starts_with?(table, ["pb", "pm", "ppc_"]), do: table
    fields = q("SELECT tnt_org_id::text, tnt_table_name, tnt_field_name, tnt_type FROM tnt_field ORDER BY 1, 2, 3")
    {fields, Map.new(tables, &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY to_jsonb(t)::text")})}
  end

  defp same!({fields, rows}) do
    {fields_now, rows_now} = everything()
    assert fields_now == fields
    for {table, former} <- rows, do: assert({table, former -- rows_now[table], rows_now[table] -- former} == {table, [], []})
  end

  defp snapshot(ref, customer), do: %{provider_subscription_id: ref, provider_customer_id: customer, plan_ref: "price_team", status: :active, current_period_start: ~U[2026-12-01 00:00:00Z], current_period_end: ~U[2030-01-01 00:00:00Z]}

  # an organisation that bills its own customer, and pays the operator for a plan
  defp books do
    {:ok, _} = Platform.sync_plans(@former, [%{key: "team", label: "Team", amount: 4900, features: [:basic, :sso], price_ref: "price_team"}])
    {:ok, %{subscription: platform}} = PlatformMirror.activate(@former, %{org_id: @org, snapshot: snapshot("sub_platform", "cus_org")})

    plan = make!(PawChart.Billing.Plan, %{org_id: @org, name: "Wellness"})
    make!(PawChart.Billing.Price, %{org_id: @org, plan_id: plan.id, unit_amount: Samen.Type.Money.from_cents(1500, :USD), interval: :monthly, active: true})
    customer = make!(PawChart.Billing.Customer, %{org_id: @org, billing_name: "Ada Lovelace", billing_email: "ada@example.test"})
    own = make!(PawChart.Billing.Subscription, %{org_id: @org, customer_id: customer.id, plan_id: plan.id, provider_subscription_ref: "sub_own"})
    %{customer: customer, own: own, platform: platform}
  end

  # what `org` earns each month in the book of `namespace`, from its ledger and from its prices, which must say the same
  defp monthly(namespace, org) do
    [subscription, event, price] = for name <- [Subscription, SubscriptionEvent, Price], do: Module.concat(namespace, name)
    assert MovementContinuity.violations(subscription_resource: subscription, event_resource: event, price_resource: price, org_id: org) == []
    event |> read!(org) |> Enum.sum_by(& &1.mrr_delta_cents)
  end

  defp person(org, role), do: %Samen.Scope{actor: %{id: Ecto.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}}
  defp seen(resource, org, role \\ :owner), do: resource |> Ash.read!(scope: person(org, role)) |> Enum.map(& &1.id) |> Enum.sort()

  describe "what it means to be paid" do
    test "the operator earns what it earned, and so does the organisation; a new subscription goes on from there", %{platform: platform} do
      assert {monthly(PawChart.Operator, @operator), monthly(PawChart.Billing, @org)} == {4900, 1500}
      move()
      assert {monthly(Suite, @operator), monthly(Suite, @org)} == {4900, 1500}

      {:ok, _} = PlatformMirror.activate(@suite, %{org_id: @other, snapshot: snapshot("sub_other", "cus_other")})
      assert monthly(Suite, @operator) == 9800
      {:ok, _} = PlatformMirror.write_snapshot(@suite, %{snapshot("sub_platform", "cus_org") | status: :unpaid}, :none)
      assert monthly(Suite, @operator) == 4900
      assert Ash.get!(Suite.Subscription, platform.id, authorize?: false).status == :unpaid
      assert monthly(Suite, @org) == 1500
    end

    test "an organisation may use what it could before, under the former names of the config too", %{platform: %{id: id}} do
      assert Platform.entitled?(@former, @org, :sso)
      move()

      # the config of the app still names its operator module: it means the suite now
      for platform <- [@suite, @former] do
        assert {:ok, %{subscription: %{id: ^id}, plan: %{name: "team"}, customer_ref: "cus_org", live?: true}} = Platform.subscription(platform, @org)
        assert Platform.entitled?(platform, @org, :sso)
        refute Platform.entitled?(platform, @org, :api_access)
        refute Platform.entitled?(platform, @other, :sso)
        assert Platform.subscription(platform, @other) == {:ok, nil}
      end

      # nothing is written twice: the plans are found where they are now
      assert {:ok, %{created: 0, updated: 0, unchanged: 1}} = Platform.sync_plans(@suite, [%{key: "team", label: "Team", amount: 4900, features: [:basic, :sso], price_ref: "price_team"}])
      assert {:ok, :duplicate} = PlatformMirror.activate(@suite, %{org_id: @org, snapshot: snapshot("sub_platform", "cus_org")})
    end
  end

  describe "who reads what" do
    setup do
      move()
      :ok
    end

    test "RED: an organisation reads nothing of the operator's book, also not its own subscription there; CONTROL: its own book, and the operator its own", %{customer: customer, own: own, platform: platform} do
      for resource <- Ash.Domain.Info.resources(Suite), %{id: id} <- read!(resource, @operator), org <- [@org, @other], role <- [:owner, :admin, :member] do
        refute id in seen(resource, org, role), "#{inspect(resource)} as #{role}"
      end

      assert seen(Suite.Subscription, @org) == [own.id]
      assert seen(Suite.Customer, @org) == [customer.id]
      assert seen(Suite.Subscription, @other) == []
      assert seen(Suite.Subscription, @operator) == [platform.id]
      assert length(seen(Suite.Entitlement, @operator)) == 2
    end

    test "RED: an organisation cannot say whom a customer stands for, on a new one or its own; CONTROL: the billing engines can", %{customer: customer} do
      for role <- [:owner, :admin] do
        create = Ash.Changeset.for_create(Suite.Customer, :create, %{org_id: @org, account_org_id: @other}, scope: person(@org, role))
        assert inspect(create.errors) =~ "account_org_id"
        update = customer_of(customer.id) |> Ash.Changeset.for_update(:update, %{account_org_id: @other}, scope: person(@org, role))
        assert inspect(update.errors) =~ "account_org_id"
      end

      assert customer_of(customer.id) |> Platform.tenant_of() == nil
      made = Suite.Customer |> Platform.stand_for(@other, %{org_id: @operator}) |> Ash.create!()
      assert made.id |> customer_of() |> Platform.tenant_of() == @other
    end

    test "the operator reads an organisation's customer masked; the organisation reads it clear", %{customer: customer} do
      row = customer.id |> customer_of() |> Ash.load!([:billing_name, :billing_email], authorize?: false)
      tenant = resolve_on_plane(row, Suite.Customer, :tenant, repo: repo())
      operator = resolve_on_plane(row, Suite.Customer, :operator, repo: repo())
      assert_two_plane!(tenant.billing_name, operator.billing_name, "Ada Lovelace")
      assert_two_plane!(tenant.billing_email, operator.billing_email, "ada@example.test")
      # POSITIVE CONTROL of the mask: the clear value is found where it is shown
      assert_leak_detected!(inspect(tenant.billing_name), "Ada Lovelace")
    end

    test "an invoice an admin writes is in the organisation's own book, also when it asks for the operator's", %{customer: customer} do
      {:ok, made} = ManualEntry.create_invoice(Suite.Invoice, %{org_id: @operator, customer_id: customer.id, amount_due_cents: 100}, person(@org, :admin))
      assert made.id in seen(Suite.Invoice, @org)
      refute made.id in seen(Suite.Invoice, @operator)
    end
  end

  defp customer_of(id), do: Ash.get!(Suite.Customer, id, authorize?: false)

  describe "whom a customer of the operator stands for" do
    test "is the column, and neither the custom field nor its definition is left" do
      assert {[[@operator, "pmc_customer", "tenant_org_id", "string"]], _} = everything()
      move()
      assert {[], _} = everything()
      assert [%{account_org_id: @org, custom: custom}] = read!(Suite.Customer, @operator)
      assert custom == %{}
      assert [%{account_org_id: nil}] = read!(Suite.Customer, @org)
    end

    test "is catalogued like every other column, and after the way back it is not" do
      catalogued = fn -> q("SELECT fld_logical_name, fld_type FROM fld_field WHERE fld_table_name = 'pbc_customer' AND fld_column_name = 'pbc_account_org_id'") end
      assert catalogued.() == []
      move()
      assert [["account_org_id", _]] = catalogued.()
      back()
      assert catalogued.() == []
    end

    test "a value that names no organisation stays in the custom field, with its definition" do
      stray = make!(PawChart.Operator.Customer, %{org_id: @operator})
      q("UPDATE pmc_customer SET pmc_custom = $2 WHERE pmc_id = $1::text::uuid", [stray.id, %{"tenant_org_id" => "none"}])
      before = everything()
      move()
      assert {[[@operator, "pbc_customer", "tenant_org_id", "string"]], _} = everything()
      assert [nil, @org] == Suite.Customer |> read!(@operator) |> Enum.map(& &1.account_org_id) |> Enum.sort()
      assert %{"tenant_org_id" => "none"} in Enum.map(read!(Suite.Customer, @operator), & &1.custom)
      back()
      same!(before)
    end

    test "a custom field of that name which an organisation has of its own is not touched", %{customer: customer} do
      Samen.CustomFields.define_field(%{org_id: @org, table_name: "pbc_customer", field_name: "tenant_org_id", type: :string}, repo())
      q("UPDATE pbc_customer SET pbc_custom = $2 WHERE pbc_id = $1::text::uuid", [customer.id, %{"tenant_org_id" => @other}])
      before = everything()
      move()
      assert %{account_org_id: nil, custom: %{"tenant_org_id" => @other}} = customer_of(customer.id)
      assert {[[@org, "pbc_customer", "tenant_org_id", "string"]], _} = everything()
      back()
      same!(before)
    end
  end

  test "the items of a subscription, a column the app added itself before it moves, go with the subscription in both books and come back", %{own: own, platform: platform} do
    for {abbrev, id, item} <- [{"pbs", own.id, "si_own"}, {"pms", platform.id, "si_platform"}],
        do: q("UPDATE #{abbrev}_subscription SET #{abbrev}_subscription_items = $1 WHERE #{abbrev}_id = $2::text::uuid", [%{"seats" => item}, id])

    before = everything()
    move()
    assert [%{subscription_items: %{"seats" => "si_own"}}] = read!(Suite.Subscription, @org)
    assert [%{subscription_items: %{"seats" => "si_platform"}}] = read!(Suite.Subscription, @operator)
    back()
    same!(before)
  end

  describe "the way back" do
    test "gives every row as it was, and the move can run again" do
      before = everything()
      move()
      assert AccountLink.linked?(repo(), Suite)
      back()
      same!(before)
      refute AccountLink.linked?(repo(), Suite)
      move()
      back()
      same!(before)
    end

    test "the column the move makes is the one `mix samen.schema.status` asks for" do
      move()
      difference = AccountLink.difference(Suite)
      column = Introspect.table(repo(), difference.table)["columns"][difference.name]
      assert Map.take(column, ["type", "null"]) == difference.expected
      back()
    end

    test "a subscription bought since the move is in the operator's own tables again, and still gives what was bought" do
      move()
      {:ok, _} = PlatformMirror.activate(@suite, %{org_id: @other, snapshot: snapshot("sub_other", "cus_other")})
      back()
      MovedSuites.run!([PawChart.Billing, PawChart.Operator])
      assert {:ok, %{customer_ref: "cus_other"}} = Platform.subscription(@former, @other)
      assert Platform.entitled?(@former, @other, :sso)
      assert monthly(PawChart.Operator, @operator) == 9800
      assert monthly(PawChart.Billing, @org) == 1500
    end
  end

  test "RED: a customer of the operator among the organisations' own stops the move, and nothing changes; CONTROL: without it both move" do
    stray = make!(PawChart.Billing.Customer, %{org_id: @operator})
    before = everything()
    error = assert_raise AdoptionError, fn -> move() end
    assert error.message =~ "pbc_customer" and error.message =~ stray.id
    same!(before)

    q("DELETE FROM pbc_customer WHERE pbc_id = $1::text::uuid", [stray.id])
    move()
    refute "pmc_customer" in Introspect.table_names(repo())
  end
end
