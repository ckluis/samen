defmodule Samen.WebTest.Pages do
  @moduledoc """
  The pages of the framework with what opens each: `{label, module, mount, params}`, over the records of `seed!/0`. `Samen.WebTest.DataCase.mount_smoke/4`
  opens one.
  """
  import Samen.WebTest.DataCase, only: [build_mount: 1, build_operator_mount: 1, build_operator_mount: 2, mount_smoke: 5]

  alias Samen.Web.AI
  alias Samen.Web.Auth
  alias Samen.Web.Automation
  alias Samen.Web.Billing
  alias Samen.Web.Chat
  alias Samen.Web.CRM
  alias Samen.Web.Csv
  alias Samen.Web.Files
  alias Samen.Web.Flags
  alias Samen.Web.Home
  alias Samen.Web.Marketing
  alias Samen.Web.Notifications
  alias Samen.Web.Onboarding
  alias Samen.Web.Operator
  alias Samen.Web.Search
  alias Samen.Web.Settings
  alias Samen.Web.Support
  alias Samen.Web.Work
  alias Samen.WebTest.Seeds

  def seed! do
    tenant = Seeds.seed_all()
    chat = Seeds.seed_chat(tenant.org_id)
    op = Samen.WebTest.Operator.Seeds.seed_all(tenants: 1)
    %{tenant: tenant, chat: chat, op: op, org: tenant.org_id, person: person!(op.operator_org_id)}
  end

  # An admin of the organization whose settings the pages show: without somebody signed in they say only that.
  defp person!(org_id) do
    user = Samen.Scopes.Identity.User |> Ash.Changeset.for_create(:create, %{org_id: org_id, handle: "ada", full_name: %Samen.Type.FullName{first: "Ada", last: "Lovelace"}}) |> Ash.create!(authorize?: false)
    Samen.Scopes.Identity.Membership |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user.id, role: :admin}) |> Ash.create!(authorize?: false)
    user
  end

  def all(%{tenant: t, chat: chat, op: op, org: org} = ctx) do
    # {label, module, mount, params} — ONE mount smoke per framework LiveView.
    tenant_surfaces = [
      # CRM (ADR-009) — lists + details
      {"crm/companies", CRM.CompaniesLive, build_mount(:crm), %{"org" => org}},
      {"crm/contacts", CRM.ContactsLive, build_mount(:crm), %{"org" => org}},
      {"crm/pipeline", CRM.PipelineLive, build_mount(:crm), %{"org" => org}},
      {"crm/company", CRM.CompanyLive, build_mount(:crm), %{"org" => org, "id" => t.crm.company.id}},
      {"crm/contact", CRM.ContactLive, build_mount(:crm), %{"org" => org, "id" => t.crm.person.id}},
      # Billing
      {"billing/overview", Billing.OverviewLive, build_mount(:billing), %{"org" => org}},
      {"billing/invoices", Billing.InvoicesLive, build_mount(:billing), %{"org" => org}},
      {"billing/plans", Billing.PlansLive, build_mount(:billing), %{"org" => org}},
      {"billing/usage", Billing.UsageLive, build_mount(:billing), %{"org" => org}},
      # Support
      {"support/tickets", Support.TicketsLive, build_mount(:support), %{"org" => org}},
      {"support/ticket", Support.TicketLive, build_mount(:support), %{"org" => org, "id" => t.support.ticket.id}},
      # T78 (spec §I5) — the agent-facing KB (`:kb_namespace` sibling-mount seam) and
      # the UNAUTHENTICATED portal (`:kb`-kind mount, no session-derived actor at all).
      {"support/kb", Support.KbLive, build_mount(:support), %{"org" => org}},
      {"portal/kb", Support.PortalKbLive, build_mount(:kb), %{"org" => org}},
      # Marketing (ADR-011)
      {"marketing/campaigns", Marketing.CampaignsLive, build_mount(:marketing), %{"org" => org}},
      {"marketing/segments", Marketing.SegmentsLive, build_mount(:marketing), %{"org" => org}},
      {"marketing/leads", Marketing.LeadsLive, build_mount(:marketing), %{"org" => org}},
      {"marketing/campaign", Marketing.CampaignLive, build_mount(:marketing), %{"org" => org, "id" => t.marketing.campaign.id}},
      # Chat (ADR-012)
      {"chat/threads", Chat.ThreadsLive, build_mount(:chat), %{"org" => org}},
      {"chat/thread", Chat.ThreadLive, build_mount(:chat), %{"org" => org, "id" => chat.thread.id}},
      # Notifications (ADR-016)
      {"notifications/inbox", Notifications.InboxLive, build_mount(:notifications), %{"org" => org}},
      {"notifications/prefs", Notifications.PreferencesLive, build_mount(:notifications), %{"org" => org}},
      # Flags (ADR-020)
      {"flags/settings", Flags.SettingsLive, build_mount(:flags), %{"org" => org}},
      # Files (ADR-026) — the preview id is a fresh uuid (the not-found render path also mounts)
      {"files/upload", Files.UploadLive, build_mount(:files), %{"org" => org}},
      {"files/preview", Files.PreviewLive, build_mount(:files), %{"org" => org, "id" => Ash.UUID.generate()}},
      # CSV import (ADR-028) — a resolvable resource on the mount's domain
      {"csv/import", Csv.ImportLive, build_mount(:csv), %{"org" => org, "resource" => "person"}},
      # Search (ADR-027)
      {"search", Search.SearchLive, build_mount(:search), %{"org" => org}},
      # Self-serve settings (ADR-029) — Identity/operator namespace; nil-user branch also mounts
      {"settings/profile", Settings.ProfileLive, build_mount(:settings), %{"org" => op.operator_org_id}},
      {"settings/api-keys", Settings.ApiKeysLive, build_mount(:settings), %{"org" => op.operator_org_id}},
      {"settings/security", Settings.SecurityLive, build_mount(:settings), %{"org" => op.operator_org_id}}
    ]

    # Operator cockpit (ADR-010) — the operator seat over its own book of business.
    op_mount = build_operator_mount(op.operator_org_id)
    op_flags_mount = build_operator_mount(op.operator_org_id, labels: %{flags_namespace: Samen.WebTest.Primitives})

    operator_surfaces = [
      {"operator/accounts", Operator.AccountsLive, op_mount, %{}},
      {"operator/account_detail", Operator.AccountDetailLive, op_mount, %{"id" => op.tenant_org_id}},
      {"operator/platform_billing", Operator.PlatformBillingLive, op_mount, %{}},
      {"operator/revenue", Operator.RevenueLive, op_mount, %{}},
      {"operator/analytics", Operator.AnalyticsLive, op_mount, %{}},
      {"operator/desk", Operator.DeskLive, op_mount, %{}},
      {"operator/flag_admin", Operator.FlagAdminLive, op_flags_mount, %{}},
      {"operator/aggregate", Operator.AggregateLive, op_mount, %{}}
    ]

    tenant_surfaces ++ operator_surfaces ++ more(ctx)
  end

  defp more(%{tenant: t, op: op, org: org} = ctx) do
    own = %{"org" => org}
    booked = %{"org" => op.tenant_org_id}
    operator_org = %{"org" => op.operator_org_id}
    console = build_operator_mount(op.operator_org_id)

    [
      {"crm/calendar", CRM.CalendarLive, build_mount(:crm), own},
      {"crm/dashboard", CRM.DashboardLive, build_mount(:crm), own},
      {"crm/sequences", CRM.SequencesLive, build_mount(:crm), own},
      {"crm/mailbox", CRM.MailboxLive, build_mount(:crm), own},
      {"crm/gallery", CRM.ContactsGalleryLive, build_mount(:crm), own},
      {"billing/dunning", Billing.DunningLive, build_mount(:billing), own},
      {"billing/plan", Billing.PlanLive, build_mount(:billing), own},
      {"billing/settings", Billing.SettingsLive, build_mount(:billing), own},
      {"work/tasks", Work.TasksLive, build_mount(:work), own},
      {"work/projects", Work.ProjectsLive, build_mount(:work), own},
      {"work/tree", Work.TaskTreeLive, build_mount(:work), own},
      {"work/timeline", Work.TimelineLive, build_mount(:work), own},
      {"automation", Automation.BuilderLive, build_mount(:automation), own},
      {"automation/new", Automation.EditorLive, build_mount(:automation), own},
      {"automation/runs", Automation.RunsLive, build_mount(:automation), own},
      {"automation/decisions", Automation.DecisionsLive, build_mount(:automation), own},
      {"ai/verbs", AI.VerbsLive, build_mount(:ai), own},
      {"ai/search", AI.SearchLive, build_mount(:ai), own},
      {"ai/crm", AI.CrmLive, build_mount(:ai), Map.put(own, "id", t.crm.person.id)},
      {"ai/analytics", AI.AnalyticsLive, build_mount(:ai), own},
      {"ai/support", AI.SupportDraftLive, build_mount(:ai), own},
      {"home", Home.HomeLive, build_mount(:settings), operator_org},
      {"onboarding", Onboarding.WizardLive, build_mount(:settings), operator_org},
      {"settings/members", Settings.MembersLive, build_mount(:settings), operator_org},
      {"settings/invitations", Settings.InvitationsLive, build_mount(:settings), operator_org},
      {"settings/password", Settings.PasswordLive, build_mount(:settings), operator_org},
      {"settings/reveal-approvals", Settings.RevealApprovalsLive, build_mount(:settings), operator_org},
      {"settings/privacy", Settings.PrivacyLive, build_mount(:settings), operator_org},
      {"settings/privacy/erasures", Settings.PrivacyErasuresLive, build_mount(:settings), operator_org},
      {"settings/privacy/data-map", Settings.DataMapLive, build_mount(:settings), operator_org},
      {"settings/email", Settings.EmailLive, build_mount(:settings), operator_org},
      {"settings/delete-account", Settings.DeleteAccountLive, build_mount(:settings), operator_org},
      {"settings/feedback", Settings.FeedbackLive, build_mount(:settings), operator_org},
      {"account-deleted", Settings.AccountDeletedLive, build_mount(:settings), %{}},
      {"email/token", Auth.EmailChangeLive, build_mount(:auth), %{"token" => "unknown"}},
      {"login", Auth.LoginLive, build_mount(:auth), %{}},
      {"signup", Auth.RegistrationLive, build_mount(:auth), %{}},
      {"reset", Auth.ResetRequestLive, build_mount(:auth), %{}},
      {"reset/token", Auth.ResetLive, build_mount(:auth), %{"token" => "unknown"}},
      {"invite", Auth.InviteAcceptLive, build_mount(:auth), %{"token" => "unknown"}},
      {"totp", Auth.TotpChallengeLive, build_mount(:auth), %{}},
      {"totp/enroll", Auth.TotpEnrollLive, build_mount(:auth), %{}},
      {"operator/desk_detail", Operator.DeskDetailLive, console, %{"id" => desk_ticket(ctx)}},
      {"operator/activity", Operator.ActivityLive, console, booked},
      {"operator/agents", Operator.AgentHealthLive, console, booked},
      {"operator/automation", Operator.AutomationHealthLive, console, booked},
      {"operator/deliverability", Operator.DeliverabilityLive, console, booked},
      {"operator/webhooks", Operator.WebhookDlqLive, console, %{}},
      {"operator/account_actions", Operator.AccountActionsLive, console, %{"id" => op.tenant_org_id}},
      {"operator/feedback", Operator.FeedbackLive, console, %{}},
      {"operator/data_map", Operator.DataMapLive, console, %{}},
      {"tenant/analytics", Samen.Web.Tenant.AnalyticsLive, build_mount(:settings), operator_org},
      {"replay", Samen.Web.Replay.IndexLive, build_mount(:settings), operator_org},
      {"ui", Samen.Web.UIKitLive, build_mount(:settings), %{}}
    ]
  end

  defp desk_ticket(%{op: %{accounts: [%{tickets: [ticket | _]} | _]}}), do: ticket.id

  @doc "What the records of `seed!/0` hold, as the seeds write it: of a value with a number in it, its parts."
  def shown_by_seeds do
    for file <- ~w(seeds.ex operator_seeds.ex), [_, text] <- Regex.scan(~r/"([^"\n]+)"/, File.read!(Path.join(__DIR__, file))),
        part <- String.split(text, ~r/#\{[^}]*\}/), part =~ ~r/\p{L}{2,}.*[ @.-]|^[A-Z][a-z]+-?$/u, uniq: true, do: String.trim(part)
  end

  @doc "The HTML of a page of `all/1`. The pages about the signed-in person and their workspace are opened by the person of `seed!/0`."
  def open(ctx, {label, module, mount, params}), do: mount_smoke(module, mount, params, extra(label), session(ctx, label))

  defp session(ctx, "home"), do: %{Samen.Web.Settings.Reads.session_key() => ctx.person.id}
  defp session(ctx, "settings/" <> _), do: %{Samen.Web.Settings.Reads.session_key() => ctx.person.id}
  defp session(_ctx, _label), do: %{}

  @doc "The assigns a page needs that only a connected socket has: `UploadLive` reads its uploads in `render/1`."
  def extra("files/upload"), do: %{upload_ref: :file_upload}
  def extra(_label), do: %{}
end
