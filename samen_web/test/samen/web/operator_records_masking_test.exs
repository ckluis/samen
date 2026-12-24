defmodule Samen.Web.OperatorRecordsMaskingTest do
  @moduledoc """
  The masking proof of the operator's record drill-in (`Samen.Web.Operator.RecordsLive`, ADR-056 D4). Green: the tenant plane, and the
  operator under a live grant, read the protected field in clear. Red: the operator without a grant gets `••••`, never the
  value and never a vault token, in the first render, in the open page and in the page's cursors. Twin: the same scans
  detect a modeled leak, and the same record on the tenant plane goes clear.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  alias Samen.Web.{Mount, Records}
  alias Samen.WebTest.Approvals
  alias Samen.WebTest.OperatorRecordsHarness, as: O
  alias Samen.WebTest.Records.Item
  alias Samen.WebTest.Repo

  @secret "MASKED-SECRET-4be2"

  setup do
    Approvals.wire!()
    people = O.setup_people()
    record = O.seed!(people.a.org.id, %{name: "alpha-record", secret: @secret})
    Map.merge(people, %{record: record, a_id: people.a.org.id})
  end

  defp cell(html), do: Regex.run(~r/<td class="record-cell record-secret">(.*?)<\/td>/s, html) |> List.last() |> String.trim()

  test "without a grant the protected field is the mask in the first render and in the open page", ctx do
    login = O.log_in(ctx.operator)
    live = login |> O.open(ctx.a_id) |> O.start_session() |> O.html()

    for html <- [O.dead_render(login, ctx.a_id), live] do
      assert html =~ "alpha-record"
      assert_masked_dom!(html, [@secret])
      assert cell(html) == mask()
      assert html =~ ">Secret</th>", "the field is present, not left out"
    end

    # the scans can fail: the same page with the value, and with a token, is caught
    assert_leak_detected!(String.replace(live, mask(), @secret), @secret)
    assert_raise ExUnit.AssertionError, fn -> assert_masked_dom!(String.replace(live, mask(), @secret) <> mask(), [@secret]) end
    assert_raise ExUnit.AssertionError, fn -> assert_masked_dom!(live <> stored_token(ctx.record), [@secret]) end
  end

  test "a live grant approved by a different person shows that record in clear, and only that record", ctx do
    other = O.seed!(ctx.a_id, %{name: "second-record", secret: "SECOND-SECRET-19"})
    grant = O.grant!(ctx.operator, ctx.record, ctx.a_id, ctx.a)
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    html = O.html(socket)

    rows = Map.new(socket.assigns.page.items, &{&1.id, &1.secret})
    assert_plane_clear!(rows[ctx.record.id], @secret)
    assert_plane_masked!(rows[other.id], "SECOND-SECRET-19")
    assert html =~ @secret
    assert html =~ mask()
    refute html =~ "SECOND-SECRET-19"
    refute_vault_token(html)

    # the window banner: which record, who approved, until when
    [banner] = Regex.run(~r/<div id="reveal-windows".*?<\/div>/s, html)
    assert banner =~ ctx.record.id
    assert banner =~ ctx.a.credential.id
    assert banner =~ Calendar.strftime(grant.expires_at, "%Y-%m-%d %H:%M")
    assert banner =~ "all protected fields"
    refute banner =~ other.id
    refute banner =~ @secret
  end

  test "a grant without a session shows nothing", ctx do
    _ = O.grant!(ctx.operator, ctx.record, ctx.a_id, ctx.a)
    login = O.log_in(ctx.operator)
    html = O.dead_render(login, ctx.a_id)
    refute html =~ @secret
    refute html =~ "alpha-record"
    assert login |> O.open(ctx.a_id) |> O.start_session() |> O.html() =~ @secret
  end

  test "a grant held by somebody else leaves the field masked", ctx do
    _ = O.grant!(ctx.b, ctx.record, ctx.a_id, ctx.a)
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    assert_masked_dom!(O.html(socket), [@secret])
    refute O.html(socket) =~ "reveal-windows"
    _ = O.grant!(ctx.operator, ctx.record, ctx.a_id, ctx.a)
    assert O.html(O.event(socket, "list_retry")) =~ @secret
  end

  test "the same record is clear on the tenant plane and masked on the page's plane", ctx do
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    [on_page] = socket.assigns.page.items

    mount = Mount.new(:records, Samen.WebTest.Records, Repo, labels: %{records_resource: Item})
    [tenant] = Records.page(mount, Samen.Web.TenantActor.system_scope(mount, ctx.a_id), %Samen.Web.ListState{sort: {:inserted_at, :desc}}).items
    assert tenant.id == on_page.id
    assert_two_plane!(tenant.secret, on_page.secret, @secret)

    [raw] = Item |> Ash.Query.ensure_selected([:secret]) |> Ash.read!(authorize?: false)
    assert_plane_clear!(resolve_on_plane(raw, Item, :tenant, repo: Repo).secret, @secret)
    assert_plane_masked!(resolve_on_plane(raw, Item, :operator, repo: Repo).secret, @secret)
  end

  test "no cursor of the page carries a vault token, and none reaches the page", ctx do
    for i <- 1..30, do: O.seed!(ctx.a_id, %{name: "bulk-#{i}", secret: "BULK-SECRET-#{i}"})
    first = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    assert first.assigns.page.has_more
    second = O.event(first, "paginate", %{"dir" => "next"})
    assert length(second.assigns.page.items) == 6

    for socket <- [first, second] do
      %{page: page, list_state: state} = socket.assigns
      cursors = Enum.reject([page.cursor, page.next_cursor, page.prev_cursor, state.cursor | state.cursor_stack], &is_nil/1)
      assert cursors != []
      body = cursor_body(cursors)
      refute_token_in_cursors!(body)
      html = O.html(socket)
      refute_vault_token(html)
      refute html =~ "BULK-SECRET"
      for {_at, id} <- cursors, do: refute(html =~ "cursor=#{id}")
    end

    assert_cursor_leak_detected!(cursor_body([{stored_token(ctx.record), ctx.record.id}]))
  end

  # The cursors in the shape `Samen.MaskingCase.cursor_leaks/1` reads: links whose `page[after]` is the encoded cursor.
  defp cursor_body(cursors) do
    links =
      for {cursor, i} <- Enum.with_index(cursors), into: %{} do
        encoded = cursor |> Tuple.to_list() |> Enum.map(&to_string/1) |> Jason.encode!() |> Base.encode64()
        {"c#{i}", "http://localhost/x?" <> URI.encode_query(%{"page[after]" => encoded})}
      end

    %{"links" => links}
  end

  defp stored_token(record) do
    %{rows: [[token]]} = Repo.query!("SELECT pii_wrr_secret FROM wrr_item WHERE wrr_id = $1", [Ecto.UUID.dump!(record.id)])
    token |> Samen.VaultTokenAssert.assert_vault_token() |> hd()
  end

  describe "a vaulted field of the operator's own (`Samen.OperatorFields`)" do
    @tax "NW-TAX-CANARY-8817"

    setup ctx do
      %{taxed: O.seed!(ctx.a_id, %{name: "taxed-record", x_tax_id: @tax})}
    end

    defp taxed_cell(socket), do: Regex.scan(~r/<td class="record-cell record-x_tax_id">(.*?)<\/td>/s, O.html(socket), capture: :all_but_first) |> Enum.map(fn [cell] -> String.trim(cell) end)

    test "red: without a grant the operator's page has the mask", ctx do
      socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
      assert mask() in taxed_cell(socket)
      assert O.html(socket) =~ ">Tax number</th>"
      assert_masked_dom!(O.html(socket), [@tax])
      refute_vault_token(O.html(socket))
    end

    test "green: a live grant on that record shows it in clear", ctx do
      _ = O.grant!(ctx.operator, ctx.taxed, ctx.a_id, ctx.a)
      socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
      assert @tax in taxed_cell(socket)
      refute_vault_token(O.html(socket))
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", ctx do
      socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
      [record] = Enum.filter(socket.assigns.page.items, &(&1.id == ctx.taxed.id))
      assert_plane_masked!(record.x_tax_id, @tax)
      [raw] = Item |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.id == ctx.taxed.id))
      assert_plane_clear!(resolve_on_plane(raw, Item, :tenant, repo: Repo).x_tax_id, @tax)
      assert_leak_detected!(String.replace(O.html(socket), mask(), @tax), @tax)
    end
  end
end
