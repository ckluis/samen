defmodule Samen.Web.OperatorAccountReferenceTest do
  @moduledoc """
  Which tenant an account row stands for (`Samen.Identity.AccountRef`): billing, admin contacts, tickets and the act-as and
  impersonation targets follow the organisation's id or the operator's own back-reference, never a slug a tenant sets.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Identity.AccountRef
  alias Samen.Web.Operator.AccountsLive
  alias Samen.Web.Operator.Reads
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity
  alias Samen.WebTest.Operator.Seeds, as: OpSeeds

  setup do
    seed = OpSeeds.seed_all(tenants: 1)
    mount = build_operator_mount(seed.operator_org_id)
    {:ok, seed: seed, mount: mount, scope: Samen.Web.Operator.scope(mount), account: hd(seed.accounts)}
  end

  defp org!(name, force) do
    Identity.Org
    |> Ash.Changeset.for_create(:create, %{name: name}, authorize?: false)
    |> then(&Enum.reduce(force, &1, fn {k, v}, cs -> Ash.Changeset.force_change_attribute(cs, k, v) end))
    |> Ash.create!()
  end

  defp rename(org, attrs) do
    scope = %Samen.Scope{actor: %{id: Ash.UUID.generate(), org_id: org.id, role: :admin, kind: :tenant, plane: :tenant}}
    org |> Ash.Changeset.for_update(:update, attrs, scope: scope) |> Ash.update(scope: scope)
  end

  defp customer_ref!(customer, ref) do
    Op.Customer
    |> Ash.get!(customer.id, authorize?: false)
    |> Ash.load!([:org_id, :custom], authorize?: false)
    |> Ash.Changeset.for_update(:update, %{custom: %{"tenant_org_id" => ref}}, authorize?: false)
    |> Ash.update!()
  end

  defp row(ctx, id), do: ctx.mount |> Reads.accounts(ctx.scope, ctx.seed.operator_org_id) |> Enum.find(&(&1.id == id))

  defp paged(ctx, id),
    do: ctx.mount |> Reads.accounts_page(ctx.scope, %Samen.Web.ListState{page_size: 50}) |> Map.fetch!(:items) |> Enum.find(&(&1.id == id))

  test "RED: an account whose slug is the text a customer names shows no billing of that customer; CONTROL: the account it belongs to does",
       ctx do
    signed_up = org!("Signed Up Co", [])
    opened = org!("Opened Co", org_id: ctx.seed.operator_org_id, slug: "opened-co")
    assert {:ok, signed_up} = rename(signed_up, %{slug: "text-reference"})

    # control: under its real reference the seeded account carries its billing, its admin and its tickets
    mine = row(ctx, ctx.account.account_org.id)
    assert mine.tenant_org_id == ctx.account.tenant_org_id
    assert mine.__mrr_cents__ == 49_900 and mine.__open_tickets__ == 2 and length(mine.__admins__) == 1

    for {org, ref} <- [{signed_up, "text-reference"}, {opened, "opened-co"}] do
      customer_ref!(ctx.account.customer, ref)

      for r <- [row(ctx, org.id), paged(ctx, org.id), Reads.account_detail(ctx.mount, ctx.scope, ctx.seed.operator_org_id, org.id).account] do
        assert r.tenant_org_id == org.id
        assert r.__customer__ == nil and r.__mrr_cents__ == 0
        assert r.__past_due__.count == 0 and r.__open_tickets__ == 0 and r.__admins__ == []
      end
    end

    # control: the same customer under the organisation's id is its billing
    customer_ref!(ctx.account.customer, String.upcase(signed_up.id))
    assert row(ctx, signed_up.id).__mrr_cents__ == 49_900
    assert row(ctx, signed_up.id).__past_due__.count == 1
  end

  test "RED: the act-as and impersonation links of an account carry the tenant's id, not its slug", ctx do
    signed_up = org!("Signed Up Co", [])
    assert {:ok, _} = rename(signed_up, %{slug: "a-chosen-slug"})
    html = render_live(AccountsLive, ctx.mount, [])

    assert html =~ "/session/org/#{signed_up.id}?return_to="
    assert html =~ "/operator/impersonate?org=#{signed_up.id}"
    refute html =~ "/session/org/a-chosen-slug"
    refute html =~ "org=a-chosen-slug"
  end

  test "RED: a filed account keeps the slug it was opened with, whatever its admin sends and whatever is loaded; CONTROL: its name changes, and the same slug again is accepted",
       ctx do
    filed = Ash.get!(Identity.Org, ctx.account.account_org.id, authorize?: false)
    thin = Identity.Org |> Ash.Query.select([:id, :name]) |> Ash.read!(authorize?: false) |> Enum.find(&(&1.id == filed.id))
    assert %Ash.NotLoaded{} = thin.org_id

    for record <- [filed, thin], slug <- ["plain-text", filed.id, "", nil, Ash.UUID.generate()] do
      result = rename(record, %{slug: slug})
      stored = Ash.get!(Identity.Org, filed.id, authorize?: false).slug
      assert stored == ctx.account.tenant_org_id, "#{inspect(slug)} was written: #{inspect(stored)}"
      if record == filed, do: assert({:error, _} = result)
    end

    assert Ash.get!(Identity.Org, filed.id, authorize?: false).slug == ctx.account.tenant_org_id
    assert row(ctx, filed.id).__mrr_cents__ == 49_900

    for record <- [filed, thin] do
      assert {:ok, _} = rename(record, %{name: "Renamed Co"})
      assert {:ok, _} = rename(record, %{slug: ctx.account.tenant_org_id})
    end
  end

  test "RED: an organisation filed under none does not take a UUID that is not its own id; CONTROL: its own id and plain text are taken" do
    org = org!("Signed Up Co", [])
    assert {:error, _} = rename(org, %{slug: Ash.UUID.generate()})
    assert {:error, _} = rename(org, %{slug: " #{String.upcase(Ash.UUID.generate())} "})
    assert {:ok, org} = rename(org, %{slug: "plain-text"})
    # 16 characters: Ecto.UUID.cast/1 reads any 16 bytes as a UUID, the slug rule does not
    assert {:ok, org} = rename(org, %{slug: "sixteen-chars-ok"})
    assert {:ok, _} = rename(org, %{slug: org.id})
  end

  test "RED: a tenant that signed up and is also in the operator's book is one account, counted once", ctx do
    tenant = org!("Signed Up Co", [])
    before = Reads.account_metrics(ctx.mount, ctx.scope, ctx.seed.operator_org_id)
    assert row(ctx, tenant.id)

    # a book written before the slug rule: today's actions refuse this slug while the tenant's row exists
    filed = org!("Signed Up Co", org_id: ctx.seed.operator_org_id)
    Samen.WebTest.Repo.query!("UPDATE woo_org SET woo_slug = $1 WHERE woo_id = $2", [tenant.id, Ecto.UUID.dump!(filed.id)])
    customer_ref!(ctx.account.customer, tenant.id)

    assert row(ctx, filed.id).__mrr_cents__ == 49_900
    assert row(ctx, tenant.id) == nil and paged(ctx, tenant.id) == nil
    assert paged(ctx, filed.id)
    after_filing = Reads.account_metrics(ctx.mount, ctx.scope, ctx.seed.operator_org_id)
    assert after_filing.accounts == before.accounts
    assert after_filing.mrr_cents == 49_900
  end

  test "the workspace directory names a filed account by the tenant it stands for", ctx do
    opened = org!("Opened Co", org_id: ctx.seed.operator_org_id, slug: "opened-co")
    names = Map.new(Reads.account_names(ctx.mount, ctx.seed.operator_org_id))
    assert names[ctx.account.tenant_org_id] == ctx.account.account_org.name
    assert names[opened.id] == "Opened Co"
    unnamed = org!("No Slug Co", org_id: ctx.seed.operator_org_id)
    refute List.keymember?(Reads.account_names(ctx.mount, ctx.seed.operator_org_id), unnamed.id, 0)
    refute Map.has_key?(names, "opened-co")
  end

  test "RED: a row read without the columns the rule needs raises instead of answering" do
    assert_raise ArgumentError, fn -> AccountRef.of(%{id: "x", org_id: %Ash.NotLoaded{}, slug: "s"}) end
    assert_raise ArgumentError, fn -> AccountRef.of(%{id: "x", org_id: "o", slug: %Ash.NotLoaded{}}) end
    assert AccountRef.of(%{id: "x", org_id: nil}) == "x"
  end
end
