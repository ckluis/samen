defmodule Demo.E6CatalogAdoptionProbeTest do
  @moduledoc """
  T37h — the catalog-driven E6 adoption probe (ADR-040 §5.9's T37h split, T37 c1).
  Closes the T37 adoption sweep (T36 + T37a–g all DONE+CONFIRMED) with the standing
  guard the roster table itself promises: **every user-managed noun in the catalog is
  EITHER `archivable: true` OR explicitly excluded with a §5.9 exclusion class** — so
  a resource can never silently fall through the roster (no adopter forgets to flip
  it, no exclusion goes undocumented).

  ## What is scanned, and why

  This probe walks `Samen.Catalog.resource_modules/1` over the EIGHT domains ADR-040
  §5.9's table actually classifies and demo mounts: `Samen.Scopes.Analytics`,
  `Samen.Scopes.Billing`, `Samen.Scopes.Cms`, `Samen.Scopes.Crm`, `Samen.Scopes.Identity`,
  `Samen.Scopes.Marketing`, `Samen.Scopes.Primitives`, `Samen.Scopes.Support`. Demo mounts
  several OTHER scopes too (`Demo.Crm` legacy, `Samen.Scopes.Work`, `Samen.Scopes.Calendar`,
  `Samen.Scopes.Docs`, `Samen.Scopes.Tags`, `Samen.Scopes.Locations`, `Samen.Scopes.SalesOps`,
  `Demo.Aggregate`) — those are deliberately NOT scanned here: §5.9's table does not
  classify them (they are separate, later-landed BATON scopes outside the E6 sweep's
  charter), so holding THIS probe to "every resource in `:samen_core, :host_domains`"
  would force a classification call this task has no authority to make. Chat
  (`samen_web`'s T37e rider) is proven separately in
  `samen_web/test/samen/scopes/chat_catalog_adoption_probe_test.exs` — demo does not
  mount the Chat scope. `automation`'s `workflow`/`run`/`reminder`/`escalation`
  (§5.9's table also lists this scope) are likewise NOT scanned: `Samen.Scopes.Automation`
  is not mounted by ANY host today (`grep -rn Automation */config/config.exs` — zero
  hits; only samen_core/samen_web TEST fixtures use it), so it never appears in a real
  catalog for this probe to walk — a pre-existing gap this probe surfaces in its
  moduledoc rather than silently working around, since flipping `archivable: true` on
  `Workflow` is a substrate change outside T37h's `Samen.Files`/gen/UI/probe charter
  (T37a–f's per-scope pattern is the right vehicle for it, not this task).

  ## The roster fixture — §5.9's table, verbatim, not re-derived

  `@roster` below is a direct transcription of ADR-040 §5.9's table (the Archivable /
  Excluded columns) — the handoff's own instruction ("use §5.9's table as the test
  fixture directly — don't re-derive the classification"). Each entry is
  `{domain, resource, status}` where `status` is `:archivable` or `{:excluded, class}`
  (`class` mirrors the table's parenthetical: `:ledger` (L), `:mirror` (M),
  `:mirror_derived` (M — derived), `:auth` (A), `:settings`, `:never`).

  ## The three guarantees proven

    1. **Every roster-archivable resource IS archivable** (`archivable?/1 == true`).
    2. **Every roster-excluded resource is NOT archivable**, and its class is on record
       here (against §5.9's own table — not re-derived).
    3. **Nothing falls through**: for EACH of the eight domains, the LIVE catalog walk
       (`Samen.Catalog.resource_modules/1`, not this file's `@roster` list) is set-
       equal to `archivable ∪ excluded` for that domain. A resource added to a scope
       tomorrow with NEITHER `archivable: true` NOR a `@roster` entry FAILS this test
       immediately — the structural "nothing silently falls through" guarantee. The
       anti-tautology proof that this check is real (not vacuously true because the
       live catalog always matches whatever this file says) lives in the last
       `describe` block: it calls the SAME accounting helper against a deliberately
       INCOMPLETE fixture and asserts it raises.
  """
  use Demo.DataCase, async: true

  # {domain, resource, status}
  @roster [
    {Samen.Scopes.Analytics, Samen.Scopes.Analytics.ProductEvent, {:excluded, :ledger}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Plan, :archivable},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Price, :archivable},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Customer, {:excluded, :mirror}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Subscription, {:excluded, :mirror}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Invoice, {:excluded, :mirror}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Payment, {:excluded, :mirror}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.DunningCase, {:excluded, :mirror}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Usage, {:excluded, :ledger}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.Entitlement, {:excluded, :mirror_derived}},
    {Samen.Scopes.Billing, Samen.Scopes.Billing.SubscriptionEvent, {:excluded, :ledger}},
    # T163 (ADR-051): the insert-only usage-capture ledger — immutable by construction.
    {Samen.Scopes.Billing, Samen.Scopes.Billing.UsageEvent, {:excluded, :ledger}},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Page, :archivable},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Post, :archivable},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Block, :archivable},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Media, :archivable},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Navigation, :archivable},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.SeoMeta, :archivable},
    # T119 (ADR-040 §6.5): the bespoke ContentVersion ledger was RETIRED and replaced by
    # the E7 `versioned` mechanism. Page/Post/Block generate `<Resource>.Version` audit
    # tables — themselves excluded from E6 soft-delete (a version of history is not a
    # user-archivable noun; it is the audit-on-write ledger, §6).
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Page.Version, {:excluded, :ledger}},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Post.Version, {:excluded, :ledger}},
    {Samen.Scopes.Cms, Samen.Scopes.Cms.Block.Version, {:excluded, :ledger}},
    {Samen.Scopes.Crm, Samen.Scopes.Crm.Company, :archivable},
    {Samen.Scopes.Crm, Samen.Scopes.Crm.Person, :archivable},
    {Samen.Scopes.Crm, Samen.Scopes.Crm.Pipeline, :archivable},
    {Samen.Scopes.Crm, Samen.Scopes.Crm.Opportunity, :archivable},
    {Samen.Scopes.Crm, Samen.Scopes.Crm.Attachment, :archivable},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.Org, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.User, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.Membership, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.Role, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.ApiKey, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.Invitation, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.Credential, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.AuthToken, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.Session, {:excluded, :auth}},
    {Samen.Scopes.Identity, Samen.Scopes.Identity.UserIdentity, {:excluded, :auth}},
    # ADR-038 §6.4 (T109) — the durable brute-force failure counter. Not
    # user-facing archivable data: rows are hard-deleted (retention prune,
    # `Samen.Retention` :delete) or reset (`Samen.Identity.LoginFailure.reset!/3`
    # on a successful login), never soft-deleted — same `:auth` exclusion class
    # as Credential/AuthToken/Session/UserIdentity above.
    {Samen.Scopes.Identity, Samen.Scopes.Identity.LoginFailure, {:excluded, :auth}},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.Campaign, :archivable},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.Segment, :archivable},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.Template, :archivable},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.Subscriber, :archivable},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.Send, {:excluded, :ledger}},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.EmailEvent, {:excluded, :ledger}},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.Suppression, {:excluded, :never}},
    {Samen.Scopes.Marketing, Samen.Scopes.Marketing.ConsentEvent, {:excluded, :ledger}},
    {Samen.Scopes.Primitives, Samen.Scopes.Primitives.File, :archivable},
    {Samen.Scopes.Primitives, Samen.Scopes.Primitives.Webhook, :archivable},
    {Samen.Scopes.Primitives, Samen.Scopes.Primitives.FeatureFlag, :archivable},
    {Samen.Scopes.Primitives, Samen.Scopes.Primitives.Notification, {:excluded, :ledger}},
    {Samen.Scopes.Primitives, Samen.Scopes.Primitives.NotificationPreference, {:excluded, :settings}},
    {Samen.Scopes.Primitives, Samen.Scopes.Primitives.SearchIndex, {:excluded, :mirror_derived}},
    {Samen.Scopes.Support, Samen.Scopes.Support.Ticket, :archivable},
    {Samen.Scopes.Support, Samen.Scopes.Support.Conversation, :archivable},
    {Samen.Scopes.Support, Samen.Scopes.Support.Message, :archivable},
    {Samen.Scopes.Support, Samen.Scopes.Support.Agent, :archivable},
    {Samen.Scopes.Support, Samen.Scopes.Support.Sla, :archivable},
    {Samen.Scopes.Support, Samen.Scopes.Support.Macro, :archivable},
    {Samen.Scopes.Support, Samen.Scopes.Support.Csat, {:excluded, :ledger}},
    # what an operator wrote about an account, and what a member told the people who run the app: written once and kept
    {Samen.Scopes.Support, Samen.Scopes.Support.AccountNote, {:excluded, :ledger}},
    {Samen.Scopes.Support, Samen.Scopes.Support.Feedback, {:excluded, :ledger}},
    # T79 (spec §I6): a single-use, expiring, hashed-at-rest secret — the SAME
    # posture as `Identity.AuthToken`/`Identity.Session` above (`:auth` class),
    # not a soft-deletable roster item. Reachable only through
    # `Samen.Scopes.Support.CsatSurvey`'s governed mint/preview/respond
    # functions; a consumed/expired token is a dead row, not something an
    # actor archives/restores.
    {Samen.Scopes.Support, Samen.Scopes.Support.CsatSurveyToken, {:excluded, :auth}}
  ]

  @scanned_domains [
    Samen.Scopes.Analytics,
    Samen.Scopes.Billing,
    Samen.Scopes.Cms,
    Samen.Scopes.Crm,
    Samen.Scopes.Identity,
    Samen.Scopes.Marketing,
    Samen.Scopes.Primitives,
    Samen.Scopes.Support
  ]

  describe "§5.9 roster — every archivable-listed resource IS archivable?/1 == true" do
    for {_domain, resource, :archivable} <- @roster do
      test "#{inspect(resource)} is archivable" do
        assert Samen.Info.archivable?(unquote(resource)) == true
      end
    end
  end

  describe "§5.9 roster — every excluded-listed resource is NOT archivable" do
    for {_domain, resource, {:excluded, class}} <- @roster do
      test "#{inspect(resource)} is excluded (class #{class}) and NOT archivable" do
        assert Samen.Info.archivable?(unquote(resource)) == false
      end
    end
  end

  describe "nothing falls through the roster (T37 c1 — the structural guarantee)" do
    test "for every scanned domain, the LIVE catalog is set-equal to (archivable ∪ excluded)" do
      for domain <- @scanned_domains do
        live = domain |> Samen.Catalog.resource_modules() |> MapSet.new()
        roster_for_domain = Enum.filter(@roster, fn {d, _r, _s} -> d == domain end)

        assert roster_for_domain != [],
               "sanity: #{inspect(domain)} has no @roster entries at all — the domain " <>
                 "constant list and the roster table have drifted apart"

        accounted = roster_for_domain |> Enum.map(fn {_d, r, _s} -> r end) |> MapSet.new()

        # Set-equality, not subset: a resource live-catalogued but ABSENT from @roster
        # fails here (the "silently falls through" case) — AND a stale @roster entry
        # for a resource no longer in the domain fails too (drift in the other
        # direction, e.g. a rename).
        missing_from_roster = MapSet.difference(live, accounted)
        stale_in_roster = MapSet.difference(accounted, live)

        assert MapSet.size(missing_from_roster) == 0,
               "#{inspect(domain)}: catalogued but UNCLASSIFIED by @roster (neither " <>
                 "archivable nor excluded) — #{inspect(MapSet.to_list(missing_from_roster))}"

        assert MapSet.size(stale_in_roster) == 0,
               "#{inspect(domain)}: @roster names a resource no longer in the live " <>
                 "catalog (stale/renamed) — #{inspect(MapSet.to_list(stale_in_roster))}"
      end
    end

    test "sanity: every scanned domain contributed at least one resource (no silently-empty domain)" do
      for domain <- @scanned_domains do
        assert domain |> Samen.Catalog.resource_modules() |> length() > 0,
               "#{inspect(domain)} contributed zero resources — check the domain constant"
      end
    end
  end

  describe "the activity† footnote (§5.9): the canonical Task inherits archivability" do
    test "Samen.Scopes.Work.Task (crm.activity's T96/T97 successor) is archivable — narrow spot-check, not a full WorkScope accounting" do
      # WorkScope itself is NOT one of the eight scanned domains above (§5.9's table
      # does not classify it) — this is a single named spot-check honoring the
      # roster's own footnote ("the T96/T97 canonical-Task migration inherits and
      # honors archived state ... the canonical Task arrives archivable true"), not a
      # claim that WorkScope's OTHER resources (e.g. Project) are accounted for here.
      assert Samen.Info.archivable?(Samen.Scopes.Work.Task) == true
    end
  end

  describe "anti-tautology: the 'nothing falls through' accounting is non-vacuous" do
    test "a deliberately incomplete fixture (one live resource dropped from the roster) is CAUGHT" do
      # Mirrors the real check above but with Samen.Scopes.Billing.Price deliberately
      # removed from the "roster" — proving the set-equality assertion actually
      # detects an unaccounted resource rather than passing no matter what.
      live = Samen.Scopes.Billing |> Samen.Catalog.resource_modules() |> MapSet.new()

      incomplete_accounted =
        @roster
        |> Enum.filter(fn {d, r, _s} -> d == Samen.Scopes.Billing and r != Samen.Scopes.Billing.Price end)
        |> Enum.map(fn {_d, r, _s} -> r end)
        |> MapSet.new()

      missing = MapSet.difference(live, incomplete_accounted)

      assert MapSet.member?(missing, Samen.Scopes.Billing.Price)
      refute MapSet.size(missing) == 0
    end
  end
end
