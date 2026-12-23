# MUTATION_OWNS: samen_web/lib/samen/web/records.ex
defmodule Samen.Web.SecurityPageRecordsTest do
  @moduledoc """
  ADR-056 D4: an organisation's Security page names, for every reveal request, grant, denial and end of a window, the
  operator and the record: the record by its id, linked to the organisation's own record screen, never by a field value.
  The approval queue shows the same link. Both state what a grant covers: all protected fields of one record, for the window.

  Driven with REAL spine logins, the real router and the real approvals engine. Every refusal has the positive control.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest
  import Samen.VaultTokenAssert

  alias Samen.Reveal.Grants
  alias Samen.Web.Records
  alias Samen.Web.Records.IndexLive
  alias Samen.Web.Settings.{RevealTrail, SecurityLive}
  alias Samen.WebTest.OperatorRecordsHarness, as: O
  alias Samen.WebTest.{Repo, SpineAccounts}
  alias Samen.WebTest.Records.{Item, Loose}
  alias Samen.WebTest.RoleHarness, as: H

  @endpoint Samen.WebTest.SecurityEndpoint
  @secret "SECURITY-PAGE-SECRET-71c4"
  @name "alpha-named-record"
  @operator "operator-jo"

  setup do
    Samen.WebTest.Approvals.wire!()
    accounts = H.setup_accounts()
    stranger = SpineAccounts.register!()

    Map.merge(accounts, %{
      login: H.log_in(accounts.owner),
      record: O.seed!(accounts.org_id, %{name: @name, secret: @secret}),
      stranger: stranger,
      foreign: O.seed!(stranger.org.id, %{name: "bravo-record", secret: "FOREIGN-SECRET-9"})
    })
  end

  defp request!(org_id, subject_id, reason \\ "ticket 4242") do
    {:ok, req} =
      Grants.request(%{
        subject_id: subject_id,
        requestor_id: @operator,
        reason: reason,
        resource: "Samen.WebTest.Records.Item",
        action: "reveal_wrr",
        org_id: org_id
      })

    req
  end

  defp approve!(req, ctx, opts \\ %{}) do
    {:ok, grant} = Grants.approve(req, Map.merge(%{granted_by: ctx.admin.credential.id, org_id: req.org_id}, opts))
    grant
  end

  defp served(login, path), do: login.conn |> get(path) |> html_response(200)
  defp security(ctx, login \\ nil), do: served(login || ctx.login, "/protected-settings/security?org=#{ctx.org_id}")
  defp queue(ctx), do: served(ctx.login, "/protected-settings/reveal-approvals?org=#{ctx.org_id}")
  defp focus(ctx, id), do: served(ctx.login, "/records?" <> URI.encode_query(%{"org" => ctx.org_id, "focus" => id}))

  defp mount(resource), do: Samen.Web.Mount.new(:records, Samen.WebTest.Records, Repo, labels: %{records_resource: resource})
  defp scope(ctx, resource), do: Samen.Web.TenantActor.system_scope(mount(resource), ctx.org_id)

  # The cells of the ledger row with that label, as text.
  defp row!(html, label) do
    rows = for [row] <- Regex.scan(~r/<tr[^>]*class="security-reveal-row".*?<\/tr>/s, html), row =~ label, do: row
    assert [row] = rows, "expected one #{label} row, got #{length(rows)}"

    for [_, class, cell] <- Regex.scan(~r/<td class="(reveal-[a-z]+)[^"]*"[^>]*>(.*?)<\/td>/s, row), into: %{raw: row} do
      {class, cell |> String.replace(~r/<[^>]*>/, "") |> String.split() |> Enum.join(" ")}
    end
  end

  defp href(org_id, id), do: ~s(href="/records?org=#{org_id}&amp;focus=#{id}")

  # The block about the one record a link names, or nil.
  defp focused(html), do: with([block] <- Regex.run(~r/<section id="record-focus".*?<\/section>/s, html), do: block)

  test "the page lists the request and the grant for the record, with the operator, the record and the window", ctx do
    req = request!(ctx.org_id, ctx.record.id)
    grant = approve!(req, ctx)
    html = security(ctx)

    requested = row!(html, "Reveal requested")
    assert requested["reveal-operator"] == @operator
    assert requested["reveal-record"] == ctx.record.id
    assert requested["reveal-detail"] == "ticket 4242"
    assert requested["reveal-by"] == @operator

    granted = row!(html, "Reveal granted")
    assert granted["reveal-operator"] == @operator, "the operator who may read, not the person who approved"
    assert granted["reveal-by"] == ctx.admin.credential.id
    assert granted["reveal-record"] == ctx.record.id
    assert granted["reveal-detail"] == "all protected fields of this record, for 15 minutes, until #{Calendar.strftime(grant.expires_at, "%Y-%m-%d %H:%M")} UTC"
  end

  test "a denial, a revoked grant and the end of a window name the operator and the record too", ctx do
    {:ok, _} = Grants.deny(request!(ctx.org_id, ctx.record.id), %{denied_by: ctx.admin.credential.id, org_id: ctx.org_id})
    ended = approve!(request!(ctx.org_id, ctx.record.id, "ticket 2"), ctx)
    {:ok, _} = Grants.auto_revoke(ended.id)
    stopped = approve!(request!(ctx.org_id, ctx.record.id, "ticket 3"), ctx)
    {:ok, _} = Grants.revoke(stopped.id, %{actor_id: "operator-lead"})
    # the sandbox is a transaction, so the chain event of an end is left to the sweep: run it
    for id <- [ended.id, stopped.id], do: Grants.chain_lifecycle_event(id, %{repo: Repo})

    html = security(ctx)

    for {label, by, detail} <- [
          {"Reveal denied", ctx.admin.credential.id, "reveal request denied by approver"},
          {"Reveal window expired", "system:auto_revoke", "the window ended #{Calendar.strftime(ended.expires_at, "%Y-%m-%d %H:%M")} UTC"},
          {"Reveal revoked", "operator-lead", "manual revoke"}
        ] do
      row = row!(html, label)
      assert {label, row["reveal-operator"]} == {label, @operator}
      assert {label, row["reveal-record"]} == {label, ctx.record.id}
      assert {label, row["reveal-by"]} == {label, by}
      assert {label, row["reveal-detail"]} == {label, detail}
    end
  end

  test "the record is a link to the organisation's own record screen, which shows it in clear", ctx do
    approve!(request!(ctx.org_id, ctx.record.id), ctx)
    html = security(ctx)
    assert row!(html, "Reveal requested").raw =~ href(ctx.org_id, ctx.record.id)
    assert row!(html, "Reveal granted").raw =~ href(ctx.org_id, ctx.record.id)

    block = ctx |> focus(ctx.record.id) |> focused()
    assert block =~ ctx.record.id
    assert block =~ @secret
    assert block =~ @name
    refute_vault_token(block)
    refute focused(served(ctx.login, "/records?org=#{ctx.org_id}")), "without the link there is no such block"
  end

  test "an archived record is still linked and shown, as archived", ctx do
    request!(ctx.org_id, ctx.record.id)
    refute ctx |> focus(ctx.record.id) |> focused() =~ "Archived"
    {:ok, _} = Samen.Archival.archive(ctx.record, authorize?: false)

    assert row!(security(ctx), "Reveal requested").raw =~ href(ctx.org_id, ctx.record.id)
    block = ctx |> focus(ctx.record.id) |> focused()
    assert block =~ @name
    assert block =~ "Archived"
  end

  test "neither page shows a field value or a vault token", ctx do
    approve!(request!(ctx.org_id, ctx.record.id), ctx)
    request!(ctx.org_id, ctx.record.id, "ticket 5")

    for html <- [security(ctx), queue(ctx)] do
      assert html =~ ctx.record.id
      refute html =~ @name
      refute html =~ @secret
      refute_vault_token(html)
      assert_leak_detected!(html <> @secret, @secret)
    end
  end

  test "another organisation's events are absent, and its record is never linked", ctx do
    theirs = request!(ctx.stranger.org.id, ctx.foreign.id, "ticket theirs")
    approve!(theirs, ctx)
    # a request on this organisation's chain whose subject is no record of it
    request!(ctx.org_id, ctx.foreign.id, "ticket odd")

    row = ctx |> security() |> row!("Reveal requested")
    assert row["reveal-detail"] == "ticket odd"
    assert row["reveal-record"] == ctx.foreign.id
    refute row.raw =~ "href="
    refute security(ctx) =~ "ticket theirs"
    refute security(ctx) =~ "Reveal granted"

    # control: the other organisation's own page lists both and links its record
    theirs_html = served(H.log_in(ctx.stranger), "/protected-settings/security?org=#{ctx.stranger.org.id}")
    assert row!(theirs_html, "Reveal granted").raw =~ href(ctx.stranger.org.id, ctx.foreign.id)
  end

  test "the link to another organisation's record, an unknown id and a malformed one give one answer and no record", ctx do
    answers =
      for id <- [ctx.foreign.id, Ash.UUID.generate(), "nonsense"] do
        html = focus(ctx, id)
        refute html =~ "bravo-record"
        refute html =~ "FOREIGN-SECRET-9"
        html |> focused() |> String.replace(id, "ID")
      end

    assert [same] = Enum.uniq(answers)
    assert same =~ "not in this organisation"
    refute ctx |> focus(ctx.record.id) |> focused() =~ "not in this organisation"
  end

  test "the page has no phx-click and no phx-submit when it lists reveals", ctx do
    approve!(request!(ctx.org_id, ctx.record.id), ctx)
    html = security(ctx)
    assert html =~ "security-reveal-row"
    refute html =~ "phx-click"
    refute html =~ "phx-submit"
  end

  test "the approval queue links the record and states what an approval covers", ctx do
    req = request!(ctx.org_id, ctx.record.id)
    html = queue(ctx)
    [row] = Regex.run(~r/<tr[^>]*id="reveal-approval-#{req.id}".*?<\/tr>/s, html)
    assert row =~ href(ctx.org_id, ctx.record.id)
    assert html =~ "all protected fields of this record, for 15 minutes"
    refute row =~ @name
  end

  test "a page whose router mounts no record screen, and one on the operator plane, show the id with no link", ctx do
    request!(ctx.org_id, ctx.record.id)
    html = render_live(SecurityLive, build_mount(:settings), [ctx.org_id, nil])
    assert row!(html, "Reveal requested")["reveal-record"] == ctx.record.id
    refute row!(html, "Reveal requested").raw =~ "href="

    socket = H.live_socket(ctx.login, SecurityLive, "/protected-settings/security", ctx.org_id)
    %{samen_mount: mount, acting_scope: scope} = socket.assigns
    routed = %{mount | labels: Map.put(mount.labels, Samen.UI.Nav.router_label(), Samen.WebTest.SecurityRouter)}
    assert %{} = links = RevealTrail.links(routed, scope, ctx.org_id, [ctx.record.id])
    assert Map.keys(links) == [ctx.record.id]
    assert RevealTrail.links(%{routed | plane: Samen.Web.Plane.operator("op-1", ctx.org_id, nil)}, scope, ctx.org_id, [ctx.record.id]) == %{}
  end

  test "when the operators cannot be looked up the ledger is still listed and says so", ctx do
    approve!(request!(ctx.org_id, ctx.record.id), ctx)
    # inside the test's sandbox transaction, so the rename is rolled back with it: the read fails for real
    Ecto.Adapters.SQL.query!(Repo, "ALTER TABLE rvq_reveal_request RENAME TO rvq_held")
    row = ctx |> security() |> row!("Reveal granted")
    assert row["reveal-operator"] == "temporarily unavailable"
    assert row["reveal-record"] == ctx.record.id
  end

  test "on the operator plane the linked record resolves masked: no plaintext, no vault token", ctx do
    cells = fn record -> Enum.map_join(Records.columns(record.__struct__), " ", &Records.cell(Map.get(record, &1.name))) end

    # `Loose` carries no resolution preparation: only the read itself resolves its vault field
    for {resource, record} <- [{Item, ctx.record}, {Loose, O.seed!(ctx.org_id, %{name: "loose-own", secret: @secret}, Loose)}] do
      plane = Samen.Web.Plane.operator("op-1", ctx.org_id, nil)
      assert {:ok, %{record: masked, archived?: false}} = Records.one(%{mount(resource) | plane: plane}, Samen.Web.Plane.scope(plane, ctx.org_id), record.id)
      assert_plane_masked!(masked.secret, @secret)
      assert_masked_dom!(cells.(masked), [@secret])

      # control: the same read on the tenant plane is clear, and the mask assertion notices it
      assert {:ok, %{record: clear}} = Records.one(mount(resource), scope(ctx, resource), record.id)
      assert_plane_clear!(clear.secret, @secret)
      assert_leak_detected!(cells.(clear), @secret)
    end
  end

  test "only the organisation's own records are present, live or archived, whatever the resource's policy lets through", ctx do
    own = O.seed!(ctx.org_id, %{name: "loose-own"}, Loose)
    archived = O.seed!(ctx.org_id, %{name: "loose-archived"}, Loose)
    {:ok, _} = Samen.Archival.archive(archived, authorize?: false)
    foreign = O.seed!(ctx.stranger.org.id, %{name: "loose-foreign"}, Loose)

    ids = [own.id, archived.id, foreign.id, Ash.UUID.generate(), "nonsense", nil]
    assert Enum.sort(Records.present(mount(Loose), scope(ctx, Loose), ids)) == Enum.sort([own.id, archived.id])
    assert Records.present(mount(Loose), scope(ctx, Loose), [String.upcase(own.id)]) == [String.upcase(own.id)], "an id comes back as it was given"
    assert Records.present(mount(Loose), scope(ctx, Loose), []) == []
    assert Records.present(mount(nil), scope(ctx, Loose), [own.id]) == []
    assert {:error, :not_found} = Records.one(mount(Loose), scope(ctx, Loose), foreign.id)
    assert {:ok, %{archived?: true}} = Records.one(mount(Loose), scope(ctx, Loose), archived.id)

    inject_read_faults([:records_present, :records_one])

    ExUnit.CaptureLog.capture_log(fn ->
      assert Records.present(mount(Loose), scope(ctx, Loose), [own.id]) == []
      assert {:error, :unavailable} = Records.one(mount(Loose), scope(ctx, Loose), own.id)
      assert ctx |> focus(ctx.record.id) |> focused() =~ "try again"
    end)
  end

  test "an event about another organisation's request does not name that organisation's operator", ctx do
    theirs = request!(ctx.stranger.org.id, ctx.foreign.id)
    {:ok, _} = Grants.write_audit(Repo, %{event: "denied", subject_id: ctx.foreign.id, actor_id: "someone", request_id: theirs.id, org_id: ctx.org_id, detail: "x"})
    assert row!(security(ctx), "Reveal denied")["reveal-operator"] == "not recorded"
  end

  test "an open page follows the record: archived from the list it reads as archived, and a lost actor leaves nothing", ctx do
    socket = H.open_socket(ctx.login, IndexLive, "/records", ctx.org_id, %{"focus" => ctx.record.id})
    assert focused(render_html(IndexLive, socket.assigns)) =~ @name

    socket = H.live_event(IndexLive, "archive_record", %{"id" => ctx.record.id}, socket)
    assert focused(render_html(IndexLive, socket.assigns)) =~ "Archived"

    refute focused(render_html(IndexLive, IndexLive.actor_lost(socket).assigns))
  end
end
