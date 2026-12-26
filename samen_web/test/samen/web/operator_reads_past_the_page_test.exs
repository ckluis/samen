defmodule Samen.Web.OperatorReadsPastThePageTest do
  @moduledoc """
  The operator joins (accounts, platform billing, desk) read every row in keyset pages: a book with
  more tenants than one page is counted, summed and listed in full, not cut at its first page.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.{ListState, Operator}
  alias Samen.Web.Operator.Reads
  alias Samen.WebTest.Operator.Seeds, as: OpSeeds

  # The walk's page is shrunk to 5 and the book holds 13 tenants: two full pages and a partial one prove "past the first
  # page" with a few hundred queries. The production page (200) needed 203 tenants, ~17,000 sequential round trips per test,
  # and a busy machine (load 28) ran the module past its 60 s timeout.
  @page 5
  @tenants 13

  # The seed creates a key for every subject of every tenant. This module proves paging, not key storage, so it uses the
  # in-memory key store: the file-backed one syncs every new key to disk, and several hundred syncs take as long as the disk allows.
  setup do
    previous = Application.get_env(:samen_core, :kms_adapter)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.InMemory)
    previous_page = Application.get_env(:samen_web, :operator_walk_page)
    Application.put_env(:samen_web, :operator_walk_page, @page)

    on_exit(fn ->
      if previous_page,
        do: Application.put_env(:samen_web, :operator_walk_page, previous_page),
        else: Application.delete_env(:samen_web, :operator_walk_page)

      if previous,
        do: Application.put_env(:samen_core, :kms_adapter, previous),
        else: Application.delete_env(:samen_core, :kms_adapter)
    end)

    seed = OpSeeds.seed_all(tenants: @tenants)
    mount = build_operator_mount(seed.operator_org_id)
    %{seed: seed, mount: mount, scope: Operator.scope(mount)}
  end

  test "the page-size setting is a positive integer; anything else keeps the default 200" do
    assert Reads.walk_page_size(5) == 5
    for bad <- [nil, 0, -3, 2.5, "7", :five], do: assert(Reads.walk_page_size(bad) == 200)
  end

  # Control for the shrunken page: the walk really read in pages of @page. Without it the module would still pass if the
  # config seam were ignored (13 rows fit in one production page) and would then prove nothing about paging.
  test "the walk reads in pages of the configured size (the shrunken page is in force)", ctx do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:samen, :web_test, :repo, :query],
      fn _event, _measurements, %{query: query, params: params}, _config -> send(me, {:query, query, params}) end,
      nil
    )

    try do
      assert length(Reads.account_names(ctx.mount, ctx.seed.operator_org_id)) == @tenants
    after
      :telemetry.detach(id)
    end

    queries = Stream.repeatedly(fn -> receive do {:query, q, p} -> {q, p} after 0 -> nil end end) |> Enum.take_while(& &1)

    # 13 tenants at page 5 = 3 pages (5 + 5 + 3), so each walk crosses two page boundaries; each read is limited to 5
    paged = for {q, params} <- queries, q =~ "woo_org", @page in params, do: q
    assert length(paged) >= div(@tenants, @page) + 1
  end

  test "the accounts header counts every account past the first page", ctx do
    assert {:ok, %{accounts: @tenants}} = Reads.account_metrics_result(ctx.mount, ctx.scope, ctx.seed.operator_org_id)
    assert length(Reads.account_names(ctx.mount, ctx.seed.operator_org_id)) == @tenants
  end

  test "the full list of accounts has every account past the first page", ctx do
    assert length(Reads.accounts(ctx.mount, ctx.scope, ctx.seed.operator_org_id)) == @tenants
  end

  test "platform billing lists and sums every subscription past the first page", ctx do
    billing = Reads.platform_billing(ctx.mount, ctx.scope)
    assert billing.subscriptions == @tenants

    rows = pages(ctx, %ListState{sort: {:inserted_at, :desc}, page_size: @page})
    assert length(rows) == @tenants and rows == Enum.uniq_by(rows, & &1.id)
    assert billing.active_subs == Enum.count(rows, &(&1.status == :active))

    # Positive control: the sum is exactly the sum of the rows (no row dropped from the total).
    assert billing.mrr_cents == rows |> Enum.map(& &1.__mrr_cents__) |> Enum.sum()
    assert billing.mrr_cents > 0
  end

  defp pages(ctx, state) do
    page = Reads.billing_subscriptions_page(ctx.mount, ctx.scope, state)
    assert length(page.items) <= @page
    page.items ++ if(page.has_more, do: pages(ctx, %{state | cursor: page.next_cursor}), else: [])
  end

  test "the desk lists every ticket past the first page", ctx do
    expected = ctx.seed.accounts |> Enum.map(&length(&1.tickets)) |> Enum.sum()
    assert expected > @page
    assert length(Reads.desk(ctx.mount, ctx.scope)) == expected
  end
end
