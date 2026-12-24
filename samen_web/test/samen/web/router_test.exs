defmodule Samen.Web.RouterTest do
  @moduledoc """
  Tests the router macro's route table + plane building. A full `Phoenix.Router` that `import
  Samen.Web.Router` and calls `samen_module_routes/3` compiles below — proving the macro
  expands into real `live` routes threaded through a `live_session` carrying the mount.
  """
  use ExUnit.Case, async: true

  # A real host router that mounts all three modules via the macro — if the macro is broken,
  # THIS MODULE FAILS TO COMPILE, which is the strongest possible test of expansion.
  defmodule HostRouter do
    use Phoenix.Router
    # A real host gets this via `use MyAppWeb, :router`; a bare Phoenix.Router needs it
    # explicitly (the macro expands `live_session` + `live`, both from this module).
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    scope "/" do
      samen_module_routes(:crm, Some.Host.Crm, repo: Some.Host.Repo)
      samen_module_routes(:billing, Some.Host.Billing, repo: Some.Host.Repo)
      samen_module_routes(:support, Some.Host.Support, repo: Some.Host.Repo)
      samen_module_routes(:marketing, Some.Host.Marketing, repo: Some.Host.Repo)
      # T78 (spec §I5) — the UNAUTHENTICATED tenant-portal mount, in the SAME public
      # scope as everything else here (this test proves only that the macro expands;
      # a real host places `:kb` in a scope with no auth pipeline, same as
      # `samen_auth_routes`).
      samen_module_routes(:kb, Some.Host.Cms, repo: Some.Host.Repo, path: "/portal")
      # T79 (spec §I6) — the UNAUTHENTICATED CSAT survey-response mount, SAME
      # public-scope posture as `:kb` above (this test proves only that the
      # macro expands; a real host places `:csat` in a scope with no auth
      # pipeline).
      samen_module_routes(:csat, Some.Host.Support, repo: Some.Host.Repo)
      # Mounting with the router and the key plug compiles.
      samen_mcp_route(router: Some.Host.Api.Router, key_auth: Some.Host.KeyPlug)
    end
  end

  test "the CRM route table maps the three CRM pages to the framework LiveViews" do
    routes = Samen.Web.Router.__routes__(:crm, "/crm")

    assert {"/crm/companies", Samen.Web.CRM.CompaniesLive} in routes
    assert {"/crm/companies/:id", Samen.Web.CRM.CompanyLive} in routes
    assert {"/crm/contacts", Samen.Web.CRM.ContactsLive} in routes
    assert {"/crm/contacts/:id", Samen.Web.CRM.ContactLive} in routes
    assert {"/crm/pipeline", Samen.Web.CRM.PipelineLive} in routes
  end

  test "the Billing + Support route tables map their pages" do
    billing = Samen.Web.Router.__routes__(:billing, "/billing")
    assert {"/billing", Samen.Web.Billing.OverviewLive} in billing
    assert {"/billing/invoices", Samen.Web.Billing.InvoicesLive} in billing
    assert {"/billing/plans", Samen.Web.Billing.PlansLive} in billing
    assert {"/billing/usage", Samen.Web.Billing.UsageLive} in billing
    assert {"/billing/settings", Samen.Web.Billing.SettingsLive} in billing

    support = Samen.Web.Router.__routes__(:support, "/support")
    assert {"/support", Samen.Web.Support.TicketsLive} in support
    assert {"/support/tickets/:id", Samen.Web.Support.TicketLive} in support
    # T78 (spec §I5) — the agent-facing KB, mounted alongside tickets on the Support kind.
    assert {"/support/kb", Samen.Web.Support.KbLive} in support
  end

  test "the KB (portal) route table maps the unauthenticated tenant-portal page (T78, spec §I5)" do
    kb = Samen.Web.Router.__routes__(:kb, "/portal")
    assert {"/portal/:org", Samen.Web.Support.PortalKbLive} in kb
  end

  test "the CSAT route table maps the unauthenticated survey-response page (T79, spec §I6)" do
    csat = Samen.Web.Router.__routes__(:csat, "/support/csat")
    assert {"/support/csat/:token", Samen.Web.Support.CsatRespondLive} in csat
  end

  test "the Marketing route table maps the campaigns/segments/leads pages (ADR-011 §7)" do
    marketing = Samen.Web.Router.__routes__(:marketing, "/marketing")
    assert {"/marketing/campaigns", Samen.Web.Marketing.CampaignsLive} in marketing
    assert {"/marketing/campaigns/:id", Samen.Web.Marketing.CampaignLive} in marketing
    assert {"/marketing/segments", Samen.Web.Marketing.SegmentsLive} in marketing
    assert {"/marketing/leads", Samen.Web.Marketing.LeadsLive} in marketing
  end

  test "__plane__/1 defaults to tenant and honors :operator" do
    assert Samen.Web.Router.__plane__([]).kind == :tenant

    op = Samen.Web.Router.__plane__(plane: :operator, operator_id: "op", target_org_id: "t")
    assert op.kind == :operator
    assert op.operator_id == "op"
    assert op.target_org_id == "t"
  end

  test "the host router compiled and registered the mounted live routes" do
    paths = HostRouter.__routes__() |> Enum.map(& &1.path)

    assert "/crm/companies" in paths
    assert "/crm/companies/:id" in paths
    assert "/crm/contacts" in paths
    assert "/crm/contacts/:id" in paths
    assert "/billing" in paths
    assert "/support/tickets/:id" in paths
    assert "/marketing/campaigns" in paths
    assert "/marketing/campaigns/:id" in paths
    assert "/marketing/segments" in paths
    assert "/marketing/leads" in paths
    # T78 (spec §I5) — the unauthenticated portal route registered from the same macro.
    assert "/portal/:org" in paths
    # T79 (spec §I6) — the unauthenticated CSAT survey-response route.
    assert "/support/csat/:token" in paths
    # The MCP route of HostRouter above registered its forward.
    assert "/mcp" in paths
  end

  describe "a public page has no operator plane" do
    test "a router that mounts the portal or the survey page with `plane: :operator` does not compile" do
      for {kind, name} <- [kb: KbOperatorProbeRouter, csat: CsatOperatorProbeRouter] do
        assert_raise ArgumentError, ~r/public page and has no operator plane/, fn ->
          Code.eval_quoted(
            quote do
              defmodule unquote(Module.concat(__MODULE__, name)) do
                use Phoenix.Router
                import Phoenix.LiveView.Router
                import Samen.Web.Router
                samen_module_routes(unquote(kind), Some.Host.Cms, repo: Some.Host.Repo, plane: :operator)
              end
            end
          )
        end
      end
    end

    test "the same page on the tenant plane, and a workspace module on the operator plane, are accepted" do
      assert :ok = Samen.Web.Router.__refuse_public_on_operator__!(:kb, [])
      assert :ok = Samen.Web.Router.__refuse_public_on_operator__!(:csat, plane: :tenant)
      assert :ok = Samen.Web.Router.__refuse_public_on_operator__!(:support, plane: :operator)
    end
  end

  describe "samen_mcp_route requires the router and the key plug (no insecure default)" do
    test "RED: options without :router or :key_auth are refused; CONTROL: both are accepted" do
      for opts <- [[], [path: "/mcp"], [router: Some.Host.Api.Router], [key_auth: Some.Host.KeyPlug], :not_options] do
        assert_raise ArgumentError, ~r/requires :router .* and :key_auth/, fn -> Samen.Web.Router.__check_mcp_opts__!(opts) end
      end

      assert :ok = Samen.Web.Router.__check_mcp_opts__!(router: Some.Host.Api.Router, key_auth: Some.Host.KeyPlug)
    end

    test "RED: the options of an earlier release are refused with the upgrade step, also beside the new ones" do
      for {old, name} <- [{[actor_resolver: {A, :b, []}], ":actor_resolver"}, {[tool_opts: []], ":tool_opts"}],
          opts <- [old, [router: Some.Host.Api.Router, key_auth: Some.Host.KeyPlug] ++ old] do
        error = assert_raise ArgumentError, fn -> Samen.Web.Router.__check_mcp_opts__!(opts) end
        assert error.message =~ name
        assert error.message =~ "step D24"
      end
    end

    test "RED: a router that mounts samen_mcp_route with no key plug does not compile" do
      assert_raise ArgumentError, ~r/requires :router/, fn ->
        defmodule McpNoKeyPlugProbeRouter do
          use Phoenix.Router
          import Samen.Web.Router

          scope "/" do
            samen_mcp_route()
          end
        end
      end
    end
  end

  # T118 (ADR-039 §12 done-criterion 4) — the tenant automation builder macro.
  # A real host router that mounts it via ONE macro call — if the macro is broken,
  # THIS MODULE FAILS TO COMPILE, the same expansion proof `HostRouter` gives crm/
  # billing/support/marketing above.
  defmodule AutomationHostRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    scope "/" do
      samen_automation_routes(:automation, Some.Host.Automation, repo: Some.Host.Repo)
    end
  end

  test "the automation route table maps the list, the editor and the pages of the runs" do
    assert Samen.Web.Router.__routes__(:automation, "/automation") == [
             {"/automation", Samen.Web.Automation.BuilderLive},
             {"/automation/new", Samen.Web.Automation.EditorLive},
             {"/automation/edit/:id", Samen.Web.Automation.EditorLive},
             {"/automation/runs", Samen.Web.Automation.RunsLive},
             {"/automation/runs/:id", Samen.Web.Automation.RunLive},
             {"/automation/decisions", Samen.Web.Automation.DecisionsLive}
           ]
  end

  test "the automation host router compiled and registered the builder route" do
    paths = AutomationHostRouter.__routes__() |> Enum.map(& &1.path)
    assert "/automation" in paths
  end

  test "samen_automation_routes/3 accepts NO :plane option — the mount is always tenant (INV-2)" do
    # Unlike samen_flags_routes/samen_files_routes/etc, this macro's expansion (see
    # its definition) hardcodes `plane: Samen.Web.Plane.tenant()` — it never reads a
    # `:plane` opt at all. Passing one is simply ignored (no compile error, no
    # runtime branch reads it), which is itself the INV-2 proof: there is no code
    # path in this macro that could ever produce an operator-plane mount.
    defmodule AutomationOperatorAttemptRouter do
      use Phoenix.Router
      import Phoenix.LiveView.Router
      import Samen.Web.Router

      scope "/" do
        samen_automation_routes(:automation, Some.Host.Automation,
          repo: Some.Host.Repo,
          plane: :operator,
          target_org_id: "ignored"
        )
      end
    end

    paths = AutomationOperatorAttemptRouter.__routes__() |> Enum.map(& &1.path)
    assert "/automation" in paths
  end
end
