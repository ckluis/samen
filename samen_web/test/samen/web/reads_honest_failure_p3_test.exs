defmodule Samen.Web.ReadsHonestFailureP3Test do
  @moduledoc """
  WP6 phase 3 — "a failed read never renders as empty, a zero or healthy", for the OPERATOR plane
  (accounts, platform billing, desk + ticket detail, revenue, analytics, deliverability, activity,
  fleet, webhook DLQ, aggregate) and the framework gates, and "a failed write tells the operator".

  Same shape as phases 1 and 2 (`Samen.Web.ReadsHonestFailureP2Test`): the read is made to FAIL
  through the real failure path (`inject_read_faults/1`, `Samen.Web.Reads.Guard`'s seam), and the
  screen must render the kit error state / a per-tile "couldn't load" (generic, value-free copy),
  NOT its empty-state copy, a `0`, a `$0.00` or a "healthy" default; stay alive; fail ALONE (the
  tile or pane that did not fail still renders); and recover on retry. Each is paired with a
  POSITIVE CONTROL (a genuinely empty or healthy result still renders the real thing).

  Masking: the operator plane stays masked — an error state carries no body, no name and no `vt_`
  token, and the same page with the fault cleared proves the proof is not vacuous.
  """
  import Samen.VaultTokenAssert
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog

  alias Samen.Web.ListLive
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity
  alias Samen.WebTest.Operator.Seeds, as: OpSeeds

  # -- harness ---------------------------------------------------------------------------

  defp socket_for(mount, extra \\ []) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, mount)
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> Phoenix.Component.assign(:return_to, nil)
    |> Phoenix.Component.assign(extra)
  end

  defp loaded(module, mount, load_args \\ [], extra \\ []) do
    apply(module, :load, [socket_for(mount, extra) | load_args])
  end

  defp html(module, socket), do: render_html(module, socket.assigns)

  defp event(module, socket, name, params \\ %{}) do
    {:noreply, socket} = module.handle_event(name, params, socket)
    socket
  end

  defp list_event(socket, name, params \\ %{}) do
    {:noreply, socket} = ListLive.handle_list_event(name, params, socket)
    socket
  end

  # Run `fun` under an injected fault; the failure log line it emits is swallowed (the log contract
  # is asserted in reads_guard_test).
  defp failing(fun), do: fun |> with_log() |> elem(0)

  defp assert_error_state(html) do
    assert html =~ "error-state"
    assert html =~ ~s(role="alert")
    assert html =~ "Nothing was lost"
    refute_vault_token(html)
  end

  defp refute_error_state(html), do: refute(html =~ "error-state")

  defp count(html, needle), do: length(String.split(html, needle)) - 1

  setup do
    seed = OpSeeds.seed_all(tenants: 2)
    %{seed: seed, mount: build_operator_mount(seed.operator_org_id)}
  end

  # An operator org with NO book of business: every read is genuinely empty (positive controls).
  defp empty_mount, do: build_operator_mount(Ash.UUID.generate())

  # An operator-PLANE (impersonation-shaped) mount: the odd hand-crafted mount that must fail MASKED.
  defp operator_plane_mount(seed) do
    Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo,
      plane: Samen.Web.Plane.operator("op-1", seed.operator_org_id, "s"),
      labels: %{operator_org_id: seed.operator_org_id}
    )
  end

  # ===========================================================================
  # Accounts
  # ===========================================================================

  describe "Accounts" do
    alias Samen.Web.Operator.AccountsLive

    test "a failed header read is four 'couldn't load' tiles, never 0 accounts / $0 MRR; the list stays", %{mount: mount} do
      inject_read_faults([:operator_accounts])

      socket = failing(fn -> loaded(AccountsLive, mount) end)
      rendered = html(AccountsLive, socket)

      assert socket.assigns.metrics_error == true
      assert socket.assigns.metrics == nil
      assert count(rendered, "metric-error") >= 4
      assert rendered =~ "metrics-error"
      # The tiles fail ALONE: the account list is a different read and still renders.
      assert rendered =~ "account-row"
      refute_error_state(rendered)

      clear_read_faults()
      socket = event(AccountsLive, socket, "retry_load")
      rendered = html(AccountsLive, socket)
      refute rendered =~ "metric-error"
      refute rendered =~ "metrics-error"
      assert socket.assigns.metrics.accounts == 2
    end

    test "a failed account page is the error state with a retry, not 'No accounts yet.' and no create CTA", %{mount: mount} do
      inject_read_faults([:operator_accounts_page])

      socket = failing(fn -> loaded(AccountsLive, mount) end)
      rendered = html(AccountsLive, socket)

      assert_error_state(rendered)
      refute rendered =~ "No accounts yet."
      refute rendered =~ "empty-new-account"
      assert socket.assigns.page.error == :unavailable

      clear_read_faults()
      socket = list_event(socket, "list_retry")
      rendered = html(AccountsLive, socket)
      refute_error_state(rendered)
      assert rendered =~ "account-row"
    end

    test "the org switcher reads the Org rows alone: a failed account-scoring join does not hide it", %{mount: mount} do
      names = Samen.Web.CurrentOrg.list_orgs(mount)
      assert length(names) == 2

      inject_read_faults([:operator_accounts])
      assert failing(fn -> Samen.Web.CurrentOrg.list_orgs(mount) end) == names
    end

    test "POSITIVE CONTROL: an operator with no accounts still renders the real empty state and zero tiles" do
      socket = loaded(AccountsLive, empty_mount())
      rendered = html(AccountsLive, socket)

      assert rendered =~ "No accounts yet."
      assert rendered =~ "empty-new-account"
      refute rendered =~ "metric-error"
      refute_error_state(rendered)
      assert socket.assigns.metrics.accounts == 0
    end
  end

  # ===========================================================================
  # A denial is not an outage: {:error, :forbidden} gets denial copy and no retry
  # ===========================================================================

  describe "Denial copy (N1)" do
    alias Samen.Web.Operator.{AccountDetailLive, AccountsLive, DeskDetailLive, PlatformBillingLive}

    # `Guard.run` maps an `Ash.Error.Forbidden` raise to {:error, :forbidden}; the screens must carry that kind
    # through instead of collapsing every `{:error, _}` into the outage pane.
    defp forbidden_render(module, mount, load_args, key) do
      socket = loaded(module, mount, load_args)
      html(module, Phoenix.Component.assign(socket, key, :forbidden))
    end

    test "account detail, ticket detail, platform billing and the accounts tiles say 'may not view', with no retry", %{mount: mount} do
      for {module, args, key, id} <-
            [
              {AccountDetailLive, [Ash.UUID.generate()], :load_error, "account-load-error"},
              {DeskDetailLive, [Ash.UUID.generate()], :load_error, "ticket-load-error"},
              {PlatformBillingLive, [], :load_error, "billing-load-error"}
            ] do
        rendered = forbidden_render(module, mount, args, key)

        assert rendered =~ "may not view this", inspect(module)
        refute rendered =~ "Nothing was lost", inspect(module)
        refute rendered =~ ~s(phx-click="retry_load"), inspect(module)
        assert rendered =~ id
      end

      rendered = forbidden_render(AccountsLive, mount, [], :metrics_error)
      assert rendered =~ "may not view this"
      refute rendered =~ "metrics-retry"
    end

    test "POSITIVE CONTROL: an outage on the same screens keeps the retry and the outage copy", %{mount: mount} do
      rendered = html(PlatformBillingLive, Phoenix.Component.assign(loaded(PlatformBillingLive, mount), :load_error, true))

      assert rendered =~ "Nothing was lost"
      assert rendered =~ ~s(phx-click="retry_load")
      refute rendered =~ "may not view this"
    end
  end

  # ===========================================================================
  # Desk
  # ===========================================================================

  describe "Desk" do
    alias Samen.Web.Operator.DeskLive

    test "ONE failed queue count is one 'couldn't load' tile; the other tiles keep their numbers", %{mount: mount} do
      inject_read_faults([:operator_desk_metric_breaching])

      socket = failing(fn -> loaded(DeskLive, mount) end)
      rendered = html(DeskLive, socket)

      assert socket.assigns.metric_errors == [:breaching]
      assert count(rendered, "metric-error") == 1 or count(rendered, ~s(class="sub metric-error")) == 1
      # The open count and the ticket list are different reads and still render.
      assert socket.assigns.metrics.open == 4
      assert rendered =~ "Open tickets"

      clear_read_faults()
      socket = event(DeskLive, socket, "retry_load")
      assert socket.assigns.metric_errors == []
      refute html(DeskLive, socket) =~ "metric-error"
    end

    test "a failed ticket page is the error state, not 'No tickets yet.'", %{mount: mount} do
      inject_read_faults([:operator_desk_page])

      socket = failing(fn -> loaded(DeskLive, mount) end)
      rendered = html(DeskLive, socket)

      assert_error_state(rendered)
      refute rendered =~ "No tickets yet."

      clear_read_faults()
      socket = list_event(socket, "list_retry")
      refute_error_state(html(DeskLive, socket))
      assert socket.assigns.page.items != []
    end

    test "a failed ticket archive tells the operator it was NOT deleted, with outage (not denial) copy", %{
      mount: mount,
      seed: seed
    } do
      ticket = hd(hd(seed.accounts).tickets)
      inject_read_faults([:operator_delete_ticket])

      socket = failing(fn -> loaded(DeskLive, mount) end)
      socket = failing(fn -> event(DeskLive, socket, "delete", %{"id" => ticket.id}) end)

      assert socket.assigns.delete_error =~ "was not deleted"
      refute socket.assigns.delete_error =~ "Could not delete"

      clear_read_faults()
      socket = event(DeskLive, socket, "delete", %{"id" => ticket.id})
      assert socket.assigns.delete_error == nil
    end

    test "a malformed ticket id is 'not found' and logs no failure", %{mount: mount} do
      socket = loaded(DeskLive, mount)

      log =
        capture_log(fn ->
          socket = event(DeskLive, socket, "delete", %{"id" => "not-a-uuid"})
          assert socket.assigns.delete_error =~ "Could not delete"
        end)

      refute log =~ "failed"
    end

    test "POSITIVE CONTROL: an empty desk renders the real empty state and zero counts" do
      socket = loaded(DeskLive, empty_mount())
      rendered = html(DeskLive, socket)

      assert rendered =~ "No tickets yet."
      refute rendered =~ "metric-error"
      assert socket.assigns.metric_errors == []
      assert socket.assigns.metrics == %{open: 0, breaching: 0, high: 0}
    end
  end

  # ===========================================================================
  # Desk ticket detail — message bodies are 🔒 fields: the masking proofs apply
  # ===========================================================================

  describe "Desk ticket detail" do
    alias Samen.Web.Operator.DeskDetailLive

    setup %{seed: seed} do
      %{ticket_id: hd(hd(seed.accounts).tickets).id}
    end

    test "a failed detail read is the error state with a retry, never 'Ticket not found'", %{mount: mount, ticket_id: id} do
      inject_read_faults([:operator_ticket_detail])

      socket = failing(fn -> loaded(DeskDetailLive, mount, [id]) end)
      rendered = html(DeskDetailLive, socket)

      assert_error_state(rendered)
      assert rendered =~ "ticket-load-error"
      refute rendered =~ "ticket-not-found"
      refute rendered =~ "reply-form"

      clear_read_faults()
      socket = event(DeskDetailLive, socket, "retry_load")
      rendered = html(DeskDetailLive, socket)
      refute_error_state(rendered)
      assert rendered =~ "reply-form"
    end

    test "a malformed id is 'not found' (not an outage) and logs no failure", %{mount: mount} do
      log =
        capture_log(fn ->
          rendered = html(DeskDetailLive, loaded(DeskDetailLive, mount, ["not-a-uuid"]))
          assert rendered =~ "ticket-not-found"
          refute_error_state(rendered)
        end)

      refute log =~ "failed"
    end

    test "MASKING: the operator-plane error DOM carries no body, no name and no token; the cleared page is masked",
         %{seed: seed, ticket_id: id} do
      mount = operator_plane_mount(seed)
      inject_read_faults([:operator_ticket_detail])

      rendered = html(DeskDetailLive, failing(fn -> loaded(DeskDetailLive, mount, [id]) end))

      assert_error_state(rendered)
      refute rendered =~ "Thanks for reaching out"
      refute rendered =~ OpSeeds.admin_full_name()
      refute rendered =~ "pii_"

      # Non-vacuous: with the fault cleared the SAME page renders the masked body.
      clear_read_faults()
      cleared = html(DeskDetailLive, loaded(DeskDetailLive, mount, [id]))
      assert cleared =~ "••••"
      refute cleared =~ "Thanks for reaching out"
    end

    test "a failed reply write says it was NOT posted (outage copy); the working write posts", %{mount: mount, ticket_id: id} do
      inject_read_faults([:operator_post_reply])
      socket = loaded(DeskDetailLive, mount, [id])

      socket =
        failing(fn -> event(DeskDetailLive, socket, "reply", %{"reply" => %{"body" => "Reply that must not vanish silently"}}) end)

      assert socket.assigns.reply_error =~ "nothing was posted"
      refute html(DeskDetailLive, socket) =~ "Reply that must not vanish silently"

      clear_read_faults()
      socket = event(DeskDetailLive, socket, "reply", %{"reply" => %{"body" => "Reply that lands"}})
      assert socket.assigns.reply_error == nil
      assert html(DeskDetailLive, socket) =~ "Reply that lands"
    end

    test "a failed AI draft prints fixed copy: no exception or reason term reaches the template", %{mount: mount, ticket_id: id} do
      inject_read_faults([:ai_support_draft])
      socket = loaded(DeskDetailLive, mount, [id])
      socket = failing(fn -> event(DeskDetailLive, socket, "draft_ai") end)

      assert socket.assigns.ai_error =~ "No draft was produced"
      rendered = html(DeskDetailLive, socket)
      refute rendered =~ "InjectedFault"
      refute rendered =~ "persist_unavailable"
      refute socket.assigns.ai_error =~ "{"
    end
  end

  # ===========================================================================
  # Platform billing
  # ===========================================================================

  describe "Platform billing" do
    alias Samen.Web.Operator.PlatformBillingLive

    test "a failed read is the error state, never $0.00 MRR over 'No tenant subscriptions yet.'", %{mount: mount} do
      inject_read_faults([:operator_platform_billing])

      socket = failing(fn -> loaded(PlatformBillingLive, mount) end)
      rendered = html(PlatformBillingLive, socket)

      assert_error_state(rendered)
      assert rendered =~ "billing-load-error"
      refute rendered =~ "$0.00"
      refute rendered =~ "No tenant subscriptions yet."
      refute rendered =~ "No invoices yet."

      clear_read_faults()
      socket = event(PlatformBillingLive, socket, "retry_load")
      rendered = html(PlatformBillingLive, socket)
      refute_error_state(rendered)
      assert rendered =~ "subscription-row"
    end

    test "POSITIVE CONTROL: a genuinely empty book renders $0.00 and the empty states" do
      rendered = html(PlatformBillingLive, loaded(PlatformBillingLive, empty_mount()))

      assert rendered =~ "$0.00"
      assert rendered =~ "No tenant subscriptions yet."
      refute_error_state(rendered)
    end
  end

  # ===========================================================================
  # Account detail
  # ===========================================================================

  describe "Account detail" do
    alias Samen.Web.Operator.AccountDetailLive

    setup %{seed: seed} do
      %{account_id: hd(seed.accounts).account_org.id}
    end

    test "a failed read is the error state, never 'Account not found'", %{mount: mount, account_id: id} do
      inject_read_faults([:operator_account_detail])

      socket = failing(fn -> AccountDetailLive.load(socket_for(mount), id) end)
      rendered = html(AccountDetailLive, socket)

      assert_error_state(rendered)
      assert rendered =~ "account-load-error"
      refute rendered =~ "account-missing"

      clear_read_faults()
      socket = event(AccountDetailLive, socket, "retry_load")
      rendered = html(AccountDetailLive, socket)
      refute_error_state(rendered)
      assert rendered =~ "Why this score"
    end

    test "a CSRF token that happens to contain vt_ does not fail the error-state scan (the vt_ flake, forced)", %{
      mount: mount,
      account_id: id
    } do
      # The workspace switcher renders `Plug.CSRFProtection.get_csrf_token_for/1`, a random URL-safe base64 string
      # memoized per process under this key. About 7 in 100 000 fresh processes draw one containing `vt_`, and the
      # bare `refute html =~ "vt_"` then failed once and passed on the rerun. Force that draw.
      forced = "UDsgR3RwGjsfFU0zDQwJAkIwByBELCMeevxwCBiwyT5QxAjvt_ie7DRh"
      Process.put(:plug_masked_csrf_token, forced)
      inject_read_faults([:operator_account_detail])

      socket = failing(fn -> AccountDetailLive.load(socket_for(mount), id) end)
      rendered = html(AccountDetailLive, socket)

      assert rendered =~ ~s(name="_csrf_token" value="#{forced}"), "the page must carry the forced token"
      assert rendered =~ "vt_", "control: the bare substring check this replaces WOULD have failed here" # bare-vt_-ok: the control that the OLD check fails here
      assert_error_state(rendered)
    end

    test "a malformed or unknown id is 'not found' (not an outage), with no failure logged", %{mount: mount} do
      log =
        capture_log(fn ->
          for id <- ["not-a-uuid", Ash.UUID.generate()] do
            rendered = html(AccountDetailLive, AccountDetailLive.load(socket_for(mount), id))
            assert rendered =~ "account-missing"
            refute_error_state(rendered)
          end
        end)

      refute log =~ "failed"
    end
  end

  # ===========================================================================
  # Revenue — the tiles/waterfall, the cohort grid and the plan table fail ALONE
  # ===========================================================================

  describe "Revenue" do
    alias Samen.Web.Operator.RevenueLive

    test "a failed rollup is four 'couldn't load' tiles + an error waterfall, never $0.00 / 'No revenue movements yet.'; cohorts keep rendering",
         %{mount: mount} do
      inject_read_faults([:operator_revenue_rollup])

      socket = failing(fn -> loaded(RevenueLive, mount) end)
      rendered = html(RevenueLive, socket)

      assert socket.assigns.revenue_failed == [:rollup]
      assert count(rendered, ~s(class="sub metric-error")) == 4
      assert rendered =~ "revenue-error"
      refute rendered =~ "No revenue movements yet."
      refute rendered =~ "$0.00"
      # Fails alone: the cohort grid is a separate read.
      refute rendered =~ "cohorts-error"

      clear_read_faults()
      socket = event(RevenueLive, socket, "retry_load")
      assert socket.assigns.revenue_failed == []
      refute html(RevenueLive, socket) =~ "metric-error"
    end

    test "a failed cohort read is ONLY the cohort pane; the tiles do not move", %{mount: mount} do
      inject_read_faults([:operator_revenue_cohorts])

      socket = failing(fn -> loaded(RevenueLive, mount) end)
      rendered = html(RevenueLive, socket)

      assert socket.assigns.revenue_failed == [:cohorts]
      assert rendered =~ "cohorts-error"
      refute rendered =~ "No cohorts yet."
      refute rendered =~ "metric-error"
      refute rendered =~ "revenue-error"
    end

    test "a plan loader that raises is a failed plan pane, not 'No cross-tenant plan projection wired.'", %{seed: seed} do
      mount =
        build_operator_mount(seed.operator_org_id, labels: %{revenue_plan_loader: {__MODULE__, :boom_loader, []}})

      rendered = failing(fn -> html(RevenueLive, loaded(RevenueLive, mount)) end)

      assert rendered =~ "plan-mrr-error"
      refute rendered =~ "No cross-tenant plan projection wired."
    end

    test "POSITIVE CONTROL: no loader wired is the real 'not wired' state; an empty rollup is the real empty state" do
      rendered = html(RevenueLive, loaded(RevenueLive, empty_mount()))

      assert rendered =~ "No revenue movements yet."
      assert rendered =~ "No cross-tenant plan projection wired."
      refute rendered =~ "metric-error"
      refute_error_state(rendered)
    end
  end

  def boom_loader, do: raise("loader down")

  # ===========================================================================
  # Analytics — funnel and retention fail ALONE
  # ===========================================================================

  describe "Analytics" do
    alias Samen.Web.Operator.AnalyticsLive

    test "a failed funnel is the funnel pane's error, not 'No product events yet.'; retention is untouched", %{mount: mount} do
      inject_read_faults([:operator_analytics_funnel])

      socket = failing(fn -> loaded(AnalyticsLive, mount) end)
      rendered = html(AnalyticsLive, socket)

      assert socket.assigns.analytics_failed == [:funnel]
      assert rendered =~ "funnel-error"
      refute rendered =~ "No product events yet."
      refute rendered =~ "retention-error"

      clear_read_faults()
      socket = event(AnalyticsLive, socket, "retry_load")
      assert socket.assigns.analytics_failed == []
    end

    test "a failed retention read is only the retention pane", %{mount: mount} do
      inject_read_faults([:operator_analytics_retention])

      rendered = html(AnalyticsLive, failing(fn -> loaded(AnalyticsLive, mount) end))

      assert rendered =~ "retention-error"
      refute rendered =~ "No cohorts yet."
      refute rendered =~ "funnel-error"
    end

    test "POSITIVE CONTROL: an empty rollup renders the real empty states", %{mount: mount} do
      rendered = html(AnalyticsLive, loaded(AnalyticsLive, mount))

      refute rendered =~ "funnel-error"
      refute rendered =~ "retention-error"
      assert rendered =~ "No product events yet." or rendered =~ "funnel-row"
    end
  end

  # ===========================================================================
  # Rollup tables — a host that never migrated them is the honest empty, not a permanent outage
  # ===========================================================================
  #
  # `mrr_revenue_rollup` / `paf_product_event_rollup` are host migrations; nothing `mix samen.gen.app`
  # produces creates them, yet every generated app mounts /operator/revenue and /operator/analytics.
  # REAL faults, not the seam (the seam fires before the body): DDL inside the sandbox transaction rolls back.

  describe "Rollup tables on a host that never adopted them" do
    alias Samen.Web.Operator.{AnalyticsLive, RevenueLive}
    alias Samen.Web.Reads.Adoption

    setup do
      Adoption.forget_logged(:mrr_revenue_rollup)
      Adoption.forget_logged(:paf_product_event_rollup)
      :ok
    end

    defp ddl!(sql), do: Ecto.Adapters.SQL.query!(Samen.WebTest.Repo, sql, [])

    test "revenue: a missing mrr_revenue_rollup is the honest empty, logged once as not-adopted, never an error", %{
      mount: mount
    } do
      ddl!("DROP TABLE mrr_revenue_rollup")

      {rendered, log} = with_log(fn -> html(RevenueLive, loaded(RevenueLive, mount)) end)

      assert rendered =~ "No revenue movements yet."
      refute rendered =~ "revenue-error"
      refute rendered =~ "metric-error"
      refute log =~ "read failed"
      assert log =~ "feature not adopted"

      # ONCE per node, not once per page load.
      {_, second} = with_log(fn -> loaded(RevenueLive, mount) end)
      refute second =~ "feature not adopted"
      refute second =~ "read failed"
    end

    test "revenue: a renamed column on an EXISTING table is still the error pane (and logged)", %{mount: mount} do
      ddl!("ALTER TABLE mrr_revenue_rollup RENAME COLUMN mrr_kind TO mrr_kind_renamed")

      {socket, log} = with_log(fn -> loaded(RevenueLive, mount) end)
      rendered = html(RevenueLive, socket)

      assert socket.assigns.revenue_failed == [:rollup]
      assert rendered =~ "revenue-error"
      refute rendered =~ "No revenue movements yet."
      assert log =~ "read failed"
      refute log =~ "feature not adopted"
    end

    test "analytics: a missing paf_product_event_rollup is the honest empty for BOTH panes, no error log", %{
      mount: mount
    } do
      ddl!("DROP TABLE paf_product_event_rollup")

      {socket, log} = with_log(fn -> loaded(AnalyticsLive, mount) end)
      rendered = html(AnalyticsLive, socket)

      assert socket.assigns.analytics_failed == []
      refute rendered =~ "funnel-error"
      refute rendered =~ "retention-error"
      assert rendered =~ "No product events yet."
      refute log =~ "read failed"
      assert log =~ "feature not adopted"
    end

    test "analytics: a renamed column is the error pane for the pane that reads it", %{mount: mount} do
      ddl!("ALTER TABLE paf_product_event_rollup RENAME COLUMN paf_stage TO paf_stage_renamed")

      {socket, log} = with_log(fn -> loaded(AnalyticsLive, mount) end)
      rendered = html(AnalyticsLive, socket)

      assert :funnel in socket.assigns.analytics_failed
      assert rendered =~ "funnel-error"
      refute rendered =~ "No product events yet."
      assert log =~ "read failed"
    end
  end

  # ===========================================================================
  # Deliverability — events and suppressions fail ALONE; recipients are 🔒 fields
  # ===========================================================================

  describe "Deliverability" do
    alias Samen.Web.Operator.DeliverabilityLive

    setup do
      %{org_id: Ash.UUID.generate()}
    end

    defp deliverability(org_id, actor \\ %{plane: :operator, kind: :operator}) do
      mount = build_operator_mount(Ash.UUID.generate())
      DeliverabilityLive.load(socket_for(mount), org_id, actor: actor)
    end

    test "a failed events read is the events pane's error, not 'No delivery events.'; suppressions still render", %{org_id: org_id} do
      inject_read_faults([:operator_deliverability_events])

      socket = failing(fn -> deliverability(org_id) end)
      rendered = html(DeliverabilityLive, socket)

      assert socket.assigns.detail.failed == [:events]
      assert rendered =~ "events-error"
      refute rendered =~ "No delivery events."
      refute rendered =~ "suppressions-error"
      refute_vault_token(rendered)
    end

    test "a failed suppressions read makes the per-event 'suppressed?' flag UNKNOWN, never a quiet dash", %{org_id: org_id} do
      inject_read_faults([:operator_deliverability_suppressions])

      socket = failing(fn -> deliverability(org_id) end)
      rendered = html(DeliverabilityLive, socket)

      assert socket.assigns.detail.failed == [:suppressions]
      assert rendered =~ "suppressions-error"
      refute rendered =~ "No suppressions."
      refute rendered =~ "events-error"
    end

    defp seed_event(org_id, subscriber_id, opts \\ []) do
      {:ok, :inserted, _} =
        Samen.Delivery.EmailEvent.record(Repo, %{
          provider: "p3",
          provider_event_id: "evt_p3_#{System.unique_integer([:positive])}",
          kind: "bounce",
          send_id: Ash.UUID.generate(),
          org_id: org_id,
          subscriber_id: subscriber_id,
          occurred_at: DateTime.utc_now()
        })

      if Keyword.get(opts, :suppress, false) do
        {:ok, _} = Samen.Delivery.Suppression.suppress(Repo, %{org_id: org_id, subscriber_id: subscriber_id, reason: "bounce"})
      end

      :ok
    end

    test "a failed suppressions read renders 'unknown' in the suppressed? cell of a REAL event row, never the pill or a dash", %{org_id: org_id} do
      subscriber = Ash.UUID.generate()
      seed_event(org_id, subscriber, suppress: true)

      # POSITIVE CONTROL: with the read healthy, the SAME seeded row renders the real 'suppressed' pill.
      healthy = html(DeliverabilityLive, deliverability(org_id))
      assert healthy =~ "pill-bad"
      refute healthy =~ "suppressed-unknown"

      inject_read_faults([:operator_deliverability_suppressions])
      rendered = html(DeliverabilityLive, failing(fn -> deliverability(org_id) end))

      assert rendered =~ "event-row"
      assert rendered =~ "suppressed-unknown"
      refute rendered =~ "pill-bad"
    end

    test "a person whose address could not be read is counted as not finished; an unreadable count says so; a finished list says nothing", %{org_id: org_id} do
      alias Samen.Delivery.StoppedAddress
      refute html(DeliverabilityLive, deliverability(org_id)) =~ "unfinished-addresses"

      Repo.insert!(%StoppedAddress{org_id: org_id, person_id: Ash.UUID.generate(), fingerprint: String.duplicate("A", 64)})
      Repo.insert!(%StoppedAddress{org_id: Ash.UUID.generate(), person_id: Ash.UUID.generate()})
      refute html(DeliverabilityLive, deliverability(org_id)) =~ "unfinished-addresses"

      Repo.insert!(%StoppedAddress{org_id: org_id, person_id: Ash.UUID.generate()})
      one = html(DeliverabilityLive, deliverability(org_id))
      assert one =~ "unfinished-addresses"
      assert one =~ "Not finished: the address of 1 person could not be read"
      Repo.insert!(%StoppedAddress{org_id: org_id, person_id: Ash.UUID.generate()})
      assert html(DeliverabilityLive, deliverability(org_id)) =~ "Not finished: the address of 2 people could not be read"

      inject_read_faults([:operator_deliverability_stopped_addresses])
      socket = failing(fn -> deliverability(org_id) end)
      assert socket.assigns.detail.failed == [:unfinished_addresses]
      rendered = html(DeliverabilityLive, socket)
      assert rendered =~ "Whether every address of these people is stopped couldn&#39;t be read."
      refute rendered =~ "Not finished"
      refute rendered =~ "error-state"
    end

    test "a failed recipient lookup says 'couldn't load', an unknown recipient says 'unknown' — never the same cell", %{org_id: org_id} do
      subscriber = Ash.UUID.generate()
      seed_event(org_id, subscriber)

      rendered = html(DeliverabilityLive, deliverability(org_id))
      assert rendered =~ "· unknown"
      refute rendered =~ "recipient-unavailable"

      # REAL fault: the user table loses a selected column, so the per-row lookup raises.
      user = Identity.User
      table = AshPostgres.DataLayer.Info.table(user)
      attr = Ash.Resource.Info.attribute(user, :emails)
      column = to_string(Map.get(attr, :source) || attr.name)
      ddl!("ALTER TABLE #{table} RENAME COLUMN #{column} TO #{column}_renamed")

      {socket, log} = with_log(fn -> deliverability(org_id) end)
      rendered = html(DeliverabilityLive, socket)

      assert log =~ "operator_deliverability_recipient"
      assert rendered =~ "recipient-unavailable"
      assert rendered =~ "couldn&#39;t load recipient"
      refute rendered =~ "· unknown"
    end

    test "POSITIVE CONTROL: nothing failed and nothing there renders the real empty states", %{org_id: org_id} do
      socket = deliverability(org_id)
      rendered = html(DeliverabilityLive, socket)

      assert socket.assigns.detail.failed == []
      assert rendered =~ "No suppressions."
      assert rendered =~ "No delivery events."
      refute_error_state(rendered)
    end
  end

  # ===========================================================================
  # Activity — four sub-queries fail ALONE and are NAMED
  # ===========================================================================

  describe "Activity" do
    alias Samen.Web.Operator.{ActivityLive, ActivityReads}

    setup %{seed: seed} do
      org_id = hd(seed.accounts).tenant_org_id
      operator_id = Ecto.UUID.generate()
      open_impersonation!(operator_id, org_id)
      %{org_id: org_id, operator_id: operator_id}
    end

    defp activity(mount, operator_id, org_id) do
      socket = socket_for(mount) |> with_operator_identity(operator_id)
      ActivityLive.load(socket, org_id, nil)
    end

    test "a failed sub-query is NAMED and the feed is never 'No changes in this window.'", %{
      mount: mount,
      org_id: org_id,
      operator_id: operator_id
    } do
      inject_read_faults([:operator_activity_system])

      socket = failing(fn -> activity(mount, operator_id, org_id) end)
      rendered = html(ActivityLive, socket)

      assert socket.assigns.feed.failed == [:system]
      assert_error_state(rendered)
      assert rendered =~ "system events"
      refute rendered =~ "No changes in this window."

      clear_read_faults()
      socket = event(ActivityLive, socket, "retry_load")
      assert socket.assigns.feed.failed == []
    end

    test "the read layer reports which tier failed and keeps the rest", %{mount: mount, org_id: org_id} do
      inject_read_faults([:operator_activity_impersonation, :operator_activity_history])

      feed = failing(fn -> ActivityReads.activity(mount, org_id) end)
      assert Enum.sort(feed.failed) == [:history, :impersonation]
      assert is_list(feed.items)

      clear_read_faults()
      assert ActivityReads.activity(mount, org_id).failed == []
    end

    test "POSITIVE CONTROL: a feed with nothing in the window and nothing failed renders the real empty state", %{
      mount: mount,
      org_id: org_id
    } do
      # (A real quiet org still carries its own session-open event, so the empty feed is supplied
      # through the sanctioned `:feed` seam; the read layer's `failed: []` is asserted above.)
      socket = ActivityLive.load(socket_for(mount), org_id, nil, feed: %{items: [], window_hours: 24, cutoff: nil, failed: []})
      rendered = html(ActivityLive, socket)

      assert rendered =~ "No changes in this window."
      refute_error_state(rendered)
    end
  end

  # ===========================================================================
  # Aggregate
  # ===========================================================================

  describe "Aggregate" do
    alias Samen.Web.Operator.AggregateLive

    def raising_loader, do: raise("aggregate down")
    def ok_loader, do: %{metrics: [%{label: "Tenants", value: 3}], groups: []}

    defp aggregate_mount(loader), do: build_operator_mount(Ash.UUID.generate(), labels: %{aggregate_loader: loader})

    test "a loader that raises is the error state with a retry, not 'No aggregate projection wired.'" do
      socket = failing(fn -> AggregateLive.load(socket_for(aggregate_mount({__MODULE__, :raising_loader, []}))) end)
      rendered = html(AggregateLive, socket)

      assert_error_state(rendered)
      refute rendered =~ "No aggregate projection wired."

      {:noreply, socket} = failing(fn -> AggregateLive.handle_event("retry_load", %{}, socket) end)
      assert socket.assigns.load_error == true
    end

    test "POSITIVE CONTROL: no loader is the real 'not wired' state; a working loader renders its tiles" do
      rendered = html(AggregateLive, AggregateLive.load(socket_for(build_operator_mount(Ash.UUID.generate()))))
      assert rendered =~ "No aggregate projection wired."
      refute_error_state(rendered)

      rendered = html(AggregateLive, AggregateLive.load(socket_for(aggregate_mount({__MODULE__, :ok_loader, []}))))
      assert rendered =~ "Tenants"
      refute_error_state(rendered)
    end

    test "a WIRED loader that returns no groups is 'No aggregate groups yet.', never 'No aggregate projection wired.'" do
      rendered = html(AggregateLive, AggregateLive.load(socket_for(aggregate_mount({__MODULE__, :ok_loader, []}))))

      assert rendered =~ "No aggregate groups yet."
      refute rendered =~ "No aggregate projection wired."
    end
  end

  # ===========================================================================
  # Fleet cockpit
  # ===========================================================================

  describe "Fleet cockpit" do
    alias Samen.Fleet.{AdminActor, Registry}
    alias Samen.Web.Operator.FleetLive

    @ns Samen.WebTest.Fleet
    @otp_app :samen_web_p3_fleet_test_host

    setup do
      Application.put_env(@otp_app, :fleet, mode: :manual)
      Application.put_env(@otp_app, :fleet_authority, {__MODULE__, :roles_for, [%{fleet: :operator_admin}]})

      on_exit(fn ->
        Application.delete_env(@otp_app, :fleet_authority)
        Application.delete_env(@otp_app, :fleet)
      end)

      mount =
        Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo,
          plane: Samen.Web.Plane.tenant(),
          labels: %{otp_app: @otp_app, fleet_namespace: @ns, fleet_cockpit: true}
        )

      %{fleet_mount: mount}
    end

    def roles_for(roles, _principal_id), do: roles

    defp fleet_socket(mount) do
      {:ok, socket} = FleetLive.mount(%{}, %{"samen_current_user" => "op-1"}, socket_for(mount))
      socket
    end

    defp seed_fleet_app(slug, report_overrides \\ %{}) do
      {:ok, %{app: app}} =
        Registry.register_app(@ns, %{slug: slug, display_name: slug}, AdminActor.new("seed-admin"))

      payload =
        Samen.Fleet.Report.build(app_id: "11111111-1111-4111-8111-111111111111")
        |> Samen.Fleet.Report.to_wire()
        |> Map.merge(report_overrides)

      {:ok, _} = Registry.record_report(@ns, app.id, payload, :pull)
      app
    end

    test "a failed registry read is the error state, never 'Fleet not configured', 'No products registered yet.' or 'Nothing needs attention.'",
         %{fleet_mount: mount} do
      seed_fleet_app("p3-fleet")
      inject_read_faults([:operator_fleet_read])

      socket = failing(fn -> fleet_socket(mount) end)
      rendered = html(FleetLive, socket)

      assert_error_state(rendered)
      assert rendered =~ "fleet-load-error"
      refute rendered =~ "Fleet not configured."
      refute rendered =~ "No products registered yet."
      refute rendered =~ "Nothing needs attention."

      clear_read_faults()
      socket = event(FleetLive, socket, "retry_load")
      rendered = html(FleetLive, socket)
      refute_error_state(rendered)
      assert rendered =~ "p3-fleet"
    end

    test "a real configuration gap prints fixed copy, never the inspected reason term", %{fleet_mount: mount} do
      Application.put_env(@otp_app, :fleet, mode: :bogus_mode)

      rendered = html(FleetLive, fleet_socket(mount))

      assert rendered =~ "Fleet not configured."
      assert rendered =~ "not recognised"
      refute rendered =~ "bogus_mode"
      refute rendered =~ "invalid_mode"
      refute_error_state(rendered)
    end

    test "a host with no fleet_namespace label is the configuration copy, not an outage pane, and logs no failure" do
      mount =
        Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo,
          plane: Samen.Web.Plane.tenant(),
          labels: %{otp_app: @otp_app, fleet_cockpit: true}
        )

      {socket, log} = with_log(fn -> fleet_socket(mount) end)
      rendered = html(FleetLive, socket)

      assert socket.assigns.fleet_failed == false
      assert rendered =~ "Fleet not configured."
      assert rendered =~ "no fleet namespace is wired on this mount"
      refute rendered =~ "fleet-load-error"
      refute_error_state(rendered)
      refute log =~ "read failed"
    end

    test "a namespace that names a domain with no fleet resources is configuration, not an outage" do
      mount =
        Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo,
          plane: Samen.Web.Plane.tenant(),
          labels: %{otp_app: @otp_app, fleet_namespace: Samen.WebTest.NoSuchFleet, fleet_cockpit: true}
        )

      {socket, log} = with_log(fn -> fleet_socket(mount) end)
      rendered = html(FleetLive, socket)

      assert rendered =~ "Fleet not configured."
      assert rendered =~ "has no fleet resources"
      refute_error_state(rendered)
      refute log =~ "read failed"
    end

    test "one malformed activity entry is skipped on its own; it does not blank every product's merged counts", %{fleet_mount: mount} do
      seed_fleet_app("p3-activity", %{
        "activity_counts" => [%{"event_kind" => "signup", "count" => 3}, "garbage", %{"event_kind" => "no-count"}]
      })

      socket = fleet_socket(mount)

      assert socket.assigns.t156.activity_feed == [{"signup", 3}]
    end

    test "POSITIVE CONTROL: no products registered is the real empty state", %{fleet_mount: mount} do
      rendered = html(FleetLive, fleet_socket(mount))

      assert rendered =~ "No products registered yet."
      assert rendered =~ "Nothing needs attention."
      refute_error_state(rendered)
    end
  end

  # ===========================================================================
  # Webhook DLQ — a failed read is not an empty queue; a failed replay/resolve is told
  # ===========================================================================

  describe "Webhook DLQ" do
    alias Samen.Web.Operator.WebhookDlqLive
    alias Samen.Webhook.Event

    setup do
      {:ok, :inserted, row} =
        Event.insert_received(Repo, %{
          provider: "test",
          event_id: "evt_p3_#{System.unique_integer([:positive])}",
          kind: "checkout_completed",
          domain: "billing",
          occurred_at: DateTime.utc_now(),
          payload: %{"amount" => 4900}
        })

      {:ok, dead} = Event.mark_dead(Repo, row, "handler crashed")
      %{dead: dead}
    end

    defp dlq(role) do
      loaded(WebhookDlqLive, build_operator_mount(Ash.UUID.generate()), [], samen_operator_role: role)
    end

    test "a failed envelope read is the error state, not 'No webhook envelopes.' (nothing to replay)" do
      inject_read_faults([:operator_dlq_envelopes])

      socket = failing(fn -> dlq(:operator_admin) end)
      rendered = html(WebhookDlqLive, socket)

      assert_error_state(rendered)
      assert rendered =~ "dlq-error"
      refute rendered =~ "No webhook envelopes."

      clear_read_faults()
      socket = event(WebhookDlqLive, socket, "retry_load")
      refute_error_state(html(WebhookDlqLive, socket))
    end

    test "a failed replay says so (outage copy) and the envelope stays dead; the working replay is silent", %{dead: dead} do
      inject_read_faults([:operator_dlq_replay])
      socket = dlq(:operator_admin)

      socket = failing(fn -> event(WebhookDlqLive, socket, "replay", %{"id" => dead.id}) end)

      assert socket.assigns.action_error =~ "couldn't replay"
      assert html(WebhookDlqLive, socket) =~ "dlq-action-error"
      assert Event.get(Repo, dead.id).status == "dead"

      clear_read_faults()
      socket = event(WebhookDlqLive, socket, "replay", %{"id" => dead.id})
      assert socket.assigns.action_error == nil
      assert Event.get(Repo, dead.id).status == "received"
    end

    defp ingest_jobs(event_id) do
      import Ecto.Query

      Repo.all(
        from(j in Oban.Job, where: j.worker == "Samen.Webhook.IngestWorker" and fragment("?->>'event_id' = ?", j.args, ^event_id))
      )
    end

    test "REAL FAULT: when the job cannot be enqueued the reset rolls back — the envelope stays dead, replayable, and the copy is true",
         %{dead: dead} do
      socket = dlq(:operator_admin)
      # A REAL insert failure inside the replay transaction (a CHECK no job row can satisfy; it rolls back with the
      # sandbox). A DROP TABLE would disconnect the pooled connection on the type reload, not just fail the insert.
      Ecto.Adapters.SQL.query!(Repo, "ALTER TABLE oban_jobs ADD CONSTRAINT zz_p3_no_jobs CHECK (false) NOT VALID", [])

      socket = failing(fn -> event(WebhookDlqLive, socket, "replay", %{"id" => dead.id}) end)

      row = Event.get(Repo, dead.id)
      assert row.status == "dead"
      assert row.last_error == dead.last_error
      assert row.processed_at == dead.processed_at
      assert socket.assigns.action_error =~ "nothing was changed"
      assert socket.assigns.action_error =~ "still in the dead-letter set"
      refute socket.assigns.action_error =~ "may not have been queued"
      # Still actionable: the row is in the dead set, so the replay button renders for it again.
      assert Enum.any?(socket.assigns.envelopes, &(&1.id == dead.id and &1.status == "dead"))
    end

    test "POSITIVE CONTROL: a working replay resets the envelope AND enqueues exactly one processing job", %{dead: dead} do
      assert ingest_jobs(dead.id) == []

      socket = event(WebhookDlqLive, dlq(:operator_admin), "replay", %{"id" => dead.id})

      assert socket.assigns.action_error == nil
      assert Event.get(Repo, dead.id).status == "received"
      assert [%Oban.Job{state: "available"}] = ingest_jobs(dead.id)
    end

    test "Event.replay refuses (nothing changed) when Oban's jobs table is on another repo than the envelope's", %{dead: dead} do
      repo_config = :samen_web |> Application.fetch_env!(Repo) |> Keyword.put(:pool, DBConnection.ConnectionPool)
      start_supervised!({Samen.WebTest.OtherRepo, repo_config})

      start_supervised!(
        {Oban,
         name: MismatchedOban,
         repo: Samen.WebTest.OtherRepo,
         testing: :manual,
         queues: false,
         plugins: false,
         notifier: Oban.Notifiers.Isolated}
      )

      assert {:error, :queue_repo_mismatch} = Event.replay(Repo, dead, oban: MismatchedOban)
      assert Event.get(Repo, dead.id).status == "dead"
      assert ingest_jobs(dead.id) == []
      assert {:ok, _} = Event.replay(Repo, dead)
    end

    test "a failed resolve says so and changes nothing", %{dead: dead} do
      inject_read_faults([:operator_dlq_resolve])
      socket = failing(fn -> event(WebhookDlqLive, dlq(:operator_support), "resolve", %{"id" => dead.id}) end)

      assert socket.assigns.action_error =~ "nothing was changed"
      assert Event.get(Repo, dead.id).status == "dead"
    end

    test "a read-only operator is told it may not (denial copy), not silently ignored", %{dead: dead} do
      socket = event(WebhookDlqLive, dlq(:operator_readonly), "replay", %{"id" => dead.id})

      assert socket.assigns.action_error =~ "may not change the webhook queue"
      assert Event.get(Repo, dead.id).status == "dead"
    end

    test "a malformed or already-handled id is 'no longer in the dead-letter set', with no failure logged", %{dead: dead} do
      socket = dlq(:operator_admin)

      log =
        capture_log(fn ->
          socket = event(WebhookDlqLive, socket, "replay", %{"id" => "not-a-uuid"})
          assert socket.assigns.action_error =~ "no longer in the dead-letter set"
        end)

      refute log =~ "failed"
      assert Event.get(Repo, dead.id).status == "dead"
    end
  end

  # ===========================================================================
  # Gates fail CLOSED (and say so in the log)
  # ===========================================================================

  describe "Gates" do
    alias Samen.Web.Operator.{Authz, Impersonation}

    def raising_authority(_principal), do: raise("authority down")
    def admin_authority(_principal), do: :operator_admin

    defp authz_mount(mfa), do: build_operator_mount(Ash.UUID.generate(), labels: %{operator_authority: mfa})

    test "an operator-authority seam that RAISES is not an operator (fail closed) and is reported by name" do
      log =
        capture_log(fn ->
          assert Authz.resolve_role(authz_mount({__MODULE__, :raising_authority, []}), %{}) == nil
        end)

      assert log =~ "operator_authz_resolve_role"
      refute log =~ "authority down"
    end

    test "POSITIVE CONTROL: a working authority seam still yields the role" do
      assert Authz.resolve_role(authz_mount({__MODULE__, :admin_authority, []}), %{}) == :operator_admin
    end

    test "a MALFORMED org id is a plain denial: no lookup, no failure logged, never the outage value" do
      log =
        capture_log(fn ->
          assert Impersonation.gate(Ecto.UUID.generate(), "not-a-uuid", nil) == :denied
          assert Impersonation.gate(Ecto.UUID.generate(), String.duplicate("x", 36), nil) == :denied
        end)

      refute log =~ "operator_impersonation_gate"
      refute log =~ "not-a-uuid"
    end

    test "REAL FAULT: a gate lookup that RAISES is :unavailable (not :denied), reported by name with a cast org id only",
         %{seed: seed} do
      org_id = hd(seed.accounts).tenant_org_id
      operator_id = Ecto.UUID.generate()
      open_impersonation!(operator_id, org_id)
      # POSITIVE CONTROL first: the same call with a healthy table opens.
      assert {:ok, _actor, _info} = Impersonation.gate(operator_id, org_id, nil)

      Ecto.Adapters.SQL.query!(
        Samen.WebTest.Repo,
        "ALTER TABLE imp_impersonation_session RENAME COLUMN imp_operator_id TO imp_operator_id_renamed",
        []
      )

      log = capture_log(fn -> assert Impersonation.gate(operator_id, org_id, nil) == :unavailable end)

      assert log =~ "operator_impersonation_gate"
      assert log =~ "org=#{org_id}"
    end

    test "the URL org id never reaches the log line verbatim (no log-line injection), even when the lookup fails" do
      forged = "x\n[error] cause=forged org=" <> String.duplicate("y", 30)

      log =
        capture_log(fn ->
          Samen.Web.Reads.Guard.report(:operator_impersonation_gate, forged, RuntimeError.exception("boom"))
          Samen.Web.Reads.Guard.report(:operator_impersonation_gate, %{org_id: forged}, RuntimeError.exception("boom"))
        end)

      refute log =~ "forged"
      assert log =~ "org=invalid"
    end
  end

  # ===========================================================================
  # CSV import — the per-row report shown to the uploader is value-free
  # ===========================================================================

  describe "CSV import report" do
    alias Samen.Web.Csv
    alias Samen.Scopes.Crm.{Opportunity, Person}

    # The real leak: `Ash.Error.Changes.InvalidAttribute.message/1` appends "Value: <inspect(value)>". A
    # cast failure (an INTEGER column given text) produces exactly that error; the old
    # `Exception.message/1` report echoed the cell.
    test "a cast failure names the field and the kind of failure, never the cell value (and never logs it)" do
      org_id = Ash.UUID.generate()
      scope = Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), org_id)
      sentinel = "Sentinel#{System.unique_integer([:positive])}"

      csv = Csv.serialize([["name", "probability"], ["Deal", sentinel]])

      log = capture_log(fn -> send(self(), {:report, Csv.import(Opportunity, scope, csv: csv)}) end)
      assert_received {:report, {:ok, %Csv.Report{created: 0, stopped: nil, errors: [%{row: 1, error: message}]}}}

      # Non-vacuity: the framework's own message DOES carry the value, so this assertion can fail.
      {:error, ash_error} =
        Opportunity |> Ash.Changeset.for_create(:create, %{name: "Deal", probability: sentinel, org_id: org_id}, scope: scope) |> Ash.create()

      assert Exception.message(ash_error) =~ sentinel

      assert message =~ "probability"
      refute message =~ sentinel
      refute log =~ sentinel
    end

    # The rescue path: a change that RAISES with the cell value in its message. The report carries fixed copy.
    test "a change that raises with the cell value in its message never reaches the report or the log" do
      scope = Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), Ash.UUID.generate())
      sentinel = "Sentinel#{System.unique_integer([:positive])}"
      csv = Csv.serialize([["label"], [sentinel]])

      log = capture_log(fn -> send(self(), {:report, Csv.import(Samen.WebTest.CsvBoom, scope, csv: csv)}) end)
      assert_received {:report, {:ok, %Csv.Report{} = report}}

      text = inspect(report)
      refute text =~ sentinel
      refute log =~ sentinel
      # Non-vacuity: the change really did raise with the value (the failure is not silently absent).
      assert report.created == 0
      assert report.errors != [] or report.stopped != nil
    end

    test "an outage STOPS the import: rows before it are imported, the report says where it stopped, nothing after is attempted" do
      org_id = Ash.UUID.generate()
      scope = Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), org_id)
      table = AshPostgres.DataLayer.Info.table(Person)

      column = display_name_column(Person)

      Ecto.Adapters.SQL.query!(
        Samen.WebTest.Repo,
        "ALTER TABLE #{table} ADD CONSTRAINT zz_csv_outage CHECK (position('Boom' in #{column}) = 0) NOT VALID",
        []
      )

      csv = Csv.serialize([["display_name"], ["First"], ["Second"], ["Boom row"], ["Fourth"], ["Fifth"]])

      {result, log} = with_log(fn -> Csv.import(Person, scope, csv: csv) end)
      assert {:ok, %Csv.Report{created: 2, total: 5, stopped: %{reason: :unavailable, at_row: 3}, errors: []}} = result
      refute log =~ "Boom row"

      # Rows 4 and 5 were never attempted.
      refute Enum.any?(person_names(scope), &(&1 in ["Fourth", "Fifth"]))
      assert Enum.sort(person_names(scope)) == ["First", "Second"]
    end

    defp display_name_column(resource) do
      attr = Ash.Resource.Info.attribute(resource, :display_name)
      to_string(Map.get(attr, :source) || attr.name)
    end

    defp person_names(scope), do: Person |> Ash.read!(scope: scope) |> Enum.map(& &1.display_name)

    test "a cross-org reference is refused without echoing the foreign id back in the report" do
      org_a = Ash.UUID.generate()
      org_b = Ash.UUID.generate()
      scope_a = Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), org_a)
      scope_b = Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), org_b)

      foreign =
        Samen.Scopes.Crm.Company
        |> Ash.Changeset.for_create(:create, %{name: "Foreign Co", org_id: org_b})
        |> Ash.create!(scope: scope_b)

      csv = Csv.serialize([["display_name", "company_id"], ["Bad Row", foreign.id]])

      assert {:ok, %Samen.Web.Csv.Report{created: 0, errors: [%{row: 1, error: message}]}} =
               Csv.import(Person, scope_a, csv: csv)

      refute message =~ foreign.id
      assert message =~ "company_id"
    end

    test "POSITIVE CONTROL: a valid row on a tenant plane imports without an error" do
      org_id = Ash.UUID.generate()
      scope = Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), org_id)
      csv = Csv.serialize([["display_name"], ["Fine Row"]])

      assert {:ok, %Samen.Web.Csv.Report{created: 1, errors: []}} = Csv.import(Person, scope, csv: csv)
    end
  end
end

# A resource whose create change raises with the cell value in its message (the CSV rescue-path twin).
defmodule Samen.WebTest.CsvBoom.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource Samen.WebTest.CsvBoom
  end
end

defmodule Samen.WebTest.CsvBoom do
  @moduledoc false
  use Ash.Resource, domain: Samen.WebTest.CsvBoom.Domain, data_layer: Ash.DataLayer.Ets

  ets do
    private? true
  end

  attributes do
    uuid_primary_key :id
    attribute :org_id, :uuid, public?: true
    attribute :label, :string, public?: true
  end

  actions do
    create :create do
      accept [:org_id, :label]

      change fn changeset, _ctx ->
        raise "boom #{Ash.Changeset.get_attribute(changeset, :label)}"
      end
    end
  end
end

# A second repo on the same database: Oban configured on it must not be mistaken for the envelope repo in
# `Samen.Webhook.Event.replay/3`.
defmodule Samen.WebTest.OtherRepo do
  @moduledoc false
  use Ecto.Repo, otp_app: :samen_web, adapter: Ecto.Adapters.Postgres
end
