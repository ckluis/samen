defmodule Samen.Scopes.Cms.PublicPostFilter do
  @moduledoc false
  # The `Post.:read_public` preparation (T78, spec §I5) — bakes the tenant-portal's
  # read scope into the query itself: `org_id == the caller's :org_id argument AND
  # status == :published AND visibility == :public`. A SEPARATE TOP-LEVEL module
  # (NOT inlined as `expr(...)` inside `Samen.Scopes.Cms.Blueprint.define_post/5`'s
  # `quote do` body, and NOT nested inside `Blueprint`'s own `do...end` — Elixir's
  # lexical `defmodule` nesting would then prefix its real name with
  # `Samen.Scopes.Cms.Blueprint.`, silently breaking the `prepare(...)` reference
  # below) — an inline `expr` inside the blueprint's quote is hygiene-captured to
  # the Blueprint module's own compile context (`undefined variable "org_id"`),
  # the exact bug class the Identity blueprint's `OrgIsSelf` moduledoc warns about
  # ("an inline `expr(id == …)` here would be hygiene-captured inside the
  # blueprint's quote"). This module compiles once, normally, outside any macro
  # expansion, so `Ash.Query.filter/2`'s own `expr`-equivalent macro sees real
  # field references — no hygiene issue.
  #
  # Every `:read_public` caller is UNAUTHENTICATED (no actor at all — the portal
  # has no session), so this filter is the ENTIRE authorization surface for the
  # action (paired with a `bypass` policy, not a `policy`, on the resource — see
  # `Post`'s `policies do` block in `Samen.Scopes.Cms.Blueprint.define_post/5`).
  # It cannot be relaxed by a caller's own query: `Ash.Query.filter/2` composes
  # with AND, it never replaces a prior filter.
  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, _opts, _context) do
    org_id = Ash.Query.get_argument(query, :org_id)

    Ash.Query.filter(
      query,
      org_id == ^org_id and status == :published and visibility == :public
    )
  end
end

defmodule Samen.Scopes.Cms.Blueprint do
  @moduledoc false
  # Resource-definition macros for the CMS scope (T3.5; ADR-004 blueprint).
  #
  # Objects: `page · post · block · media · navigation · seo_meta`
  # (doc §"The inherited 80%" scope table). The bespoke `content_version` ledger was
  # RETIRED in T119 (ADR-040 §6.5): content history is now the E7 audit-on-write
  # `versioned: :snapshot` mechanism (ash_paper_trail-generated `Page.Version` /
  # `Post.Version` / `Block.Version`).
  #
  # ## PII map (🔒)
  #
  # The CMS scope contains NO vault-routed PII objects — the doc's 🔒 map has no
  # mark on any CMS resource. Content is the product's authored output, not subject
  # identity data.
  #
  # ## Non-PII classification (mask-unknown-by-default proof)
  #
  # `Samen.NonPii` D9 requires EVERY field type to be classified — fields that are not
  # classified default to PII (masked). Free-text CMS fields are explicitly classified
  # as non-PII by design (the mask-unknown-by-default proof for this scope). The
  # `pii_classify` heuristic (C4) does not flag most of these because their names
  # (`title`, `body`, `content`, `slug`) are not in the PII name-token list. However,
  # the task spec (T3.5) requires the non-PII classification to be documented and
  # proven.
  #
  # Fields that receive deliberate non-PII classification via `Samen.NonPii.register/1`
  # (registered in the demo's seed task / test setup with distinct reviewers):
  #
  # | Table       | Column          | Non-PII rationale                                      |
  # |-------------|-----------------|--------------------------------------------------------|
  # | cpg_page    | cpg_title       | Published page title — authored content, not PII       |
  # | cpt_post    | cpt_title       | Blog post title — authored content, not PII            |
  # | csm_seo_meta| csm_description | SEO description — authored marketing copy, not PII     |
  #
  # `csm_description` is the most important registration: "description" can resemble
  # a free-text name-containing field, so the non-PII! classification is load-bearing
  # documentation. Without it, an auditor might question whether authored descriptions
  # could leak subject names. The explicit registration + distinct-reviewer sign-off
  # proves the field was consciously evaluated and cleared.
  #
  # See `Demo.CmsScope.NonPiiSetup` for the runtime registration calls.
  #
  # ## Draft → publish workflow
  #
  # `Page` and `Post` have a `status` bounded enum:
  # `:draft | :published | :archived`. Publish is admin-gated (`RoleAtLeast :admin`).
  # Every tracked write on `Page`/`Post`/`Block` (create/update/publish/mark_archived/
  # archive/restore) records a full-row `<Module>.Version` snapshot automatically via E7
  # `versioned: :snapshot` (ADR-040 §6.5) — content changes are auditable and reversible
  # by construction, with no caller obliged to snapshot.
  #
  # ## Intentional policy divergence — content :update is member-level (F3.4)
  #
  # Most scopes gate ALL writes behind a role floor (`create/update/destroy` require
  # admin+). CMS `Page`/`Post` **deliberately diverge**: the default `:update` action
  # (a content edit — editing draft body/title) needs the member role, the floor of every
  # suite resource, while the *lifecycle* transitions `:publish`/`:unpublish`/`:mark_archived`
  # (Tier-0 state changes with external visibility) DO require admin+. `status` and
  # `published_at` are input to no other action, and only an admin changes the `visibility`
  # of a published post (`Samen.Scopes.Cms.PublishedVisibility`). This is the correct CMS RBAC shape — an editorial team edits drafts; only
  # an admin publishes. It is called out here (and in scope-authoring guide §7) so the
  # divergence is an **explicit, documented choice**, not silent policy drift. Every
  # other CMS write resource (`Block`, `Media`, `Navigation`, `SeoMeta`) follows the
  # standard admin-gated split-read/split-write idiom.
  #
  # ## Content history — E7 `versioned: :snapshot` (ADR-040 §6.5, T119)
  #
  # Content history is the E7 audit-on-write mechanism: `Page`/`Post`/`Block` declare
  # `versioned: :snapshot`, so ash_paper_trail generates a governed `<Module>.Version`
  # resource (allocator-owned abbrev, prefixed columns, mirrored `org_id`, OrgScope,
  # catalog, `no_plaintext_pii` roster — §6.2) and records a full-row snapshot on every
  # tracked write. The retired bespoke `ContentVersion` was a pre-1.0 destructive break
  # (§6.5): it required callers to remember `:create_version` (which the lifecycle never
  # actually did), whereas E7 versions by construction. History is read from the Version
  # resources; version rows never persist raw action inputs (`store_action_inputs? false`,
  # INV-1). This tier stays disjoint from the governance `aud_event` hash-chain (§7.4).
  #
  # ## Tier-0 config rows
  #
  # `Navigation` is the CMS Tier-0 config-row resource: one row per navigation item
  # per org (e.g. main menu entry, footer link). Admins bend the nav structure without
  # forking the product.
  #
  # ## Soft-delete adoption (ADR-040 §5.9, T37b) — `page ▸cascade block, post, media,
  # ## navigation, seo_meta`
  #
  # Five of the six writable resources are `archivable: true`: `page`, `post`,
  # `media`, `navigation`, `seo_meta`. `block` is archivable too, and is the ONE
  # declared composition cascade in this scope: archiving a `page` cascades to
  # archive its `block`s at the same instant (`Samen.Scopes.Cms.CascadeArchive`),
  # and restoring a `page` restores exactly the same-instant-archived blocks
  # (`Samen.Scopes.Cms.CascadeRestore`) — see those modules' docs for why this
  # scope does NOT use ash_archival's `archive_related` DSL option directly.
  # `seo_meta`'s `page`/`post` belongs_to relationships are NOT cascades (§5.4
  # default no-cascade) — an archived page/post's seo_meta row stays live but its
  # relationship load correctly resolves to `nil` (the read-preparation leak
  # surface every adopting scope must red-test, §5.5).
  #
  # The former `content_version` ledger is retired (T119, ADR-040 §6.5) — replaced by
  # the E7 `versioned` Version resources, which are neither archivable nor themselves
  # versioned (a version of a version is meaningless).
  #
  # ### The `:archive` name collision — `page`/`post`'s pre-existing content-status
  # ### action renamed to `:mark_archived`
  #
  # `Page` and `Post` already had a hand-authored `update :archive` action (sets
  # the `status` enum to `:archived` — a content-workflow/visibility transition,
  # draft → published → **archived**, wholly independent of soft-delete). ADR-040
  # §5.2 reserves the name `:archive` for the E6 substrate's own destroy action
  # (`use Samen.Resource, archivable: true` injects `destroy :archive`). Two
  # actions cannot share one name on the same Ash resource, so the pre-existing
  # content-status action is renamed `:mark_archived` here (same body, same
  # policy gate — admin-gated alongside `:publish`). This is a NEW resolution
  # pattern (the first resource in the foundry where a business-domain action
  # collided with an E6-reserved name); every other CMS action name is
  # untouched. The `status` enum itself still has an `:archived` VALUE (data,
  # not an action name) — no collision there, only the action needed renaming.
  #
  # ## Storage-name discipline
  #
  # Every column is `<abbrev>_<name>` (self-qualifying storage, injected by the Samen
  # base macro). The public API/catalog only ever sees the logical name, never the
  # storage name.

  # which resources of the scope a definition refers to, after its own five arguments, which one has archival signals, and which ones
  # the versioning generates (`Samen.Suite`)
  @doc false
  def links, do: [page: [:block], block: [:page], seo_meta: [:page, :post]]

  @doc false
  def signals, do: [:page]

  @doc false
  def versions, do: [:page_version, :post_version, :block_version]

  # ---------------------------------------------------------------------------
  # Page — a published/draft page. Org-scoped. No PII.
  # Draft → publish workflow (status bounded enum). Admin-gated publish.
  # ---------------------------------------------------------------------------
  defmacro define_page(module, otp_app, domain, repo, abbrev, block_mod, signals_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        CMS.Page — a content page (doc scope table `page`). Org-scoped. No PII.

        Carries a draft→publish workflow via the `status` bounded enum:
        `:draft | :published | :archived`. Publish is admin-gated.

        ## Content history (ADR-040 §6.5, T119)

        `versioned: :snapshot` (E7 audit-on-write). EVERY tracked write — create,
        update, publish, `:mark_archived`, and the E6 `:archive`/`:restore` — records a
        full-row `Page.Version` snapshot automatically (ash_paper_trail), fixing the
        long-standing gap where status transitions promised a version but only
        `set_attribute`'d. History is read from `<Module>.Version` (the retired bespoke
        `ContentVersion` is gone — §6.5). No caller need remember to snapshot.

        Free-text fields (`title`, `body`, `slug`) are deliberately classified as
        non-PII (authored content — see `Samen.Scopes.Cms.Blueprint` moduledoc
        and `Demo.CmsScope.NonPiiSetup`).

        ## Soft-delete (ADR-040 §5.9, T37b)

        Archivable. The pre-existing content-status transition (`status` →
        `:archived`) is exposed as `:mark_archived` (renamed from `:archive` —
        see `Samen.Scopes.Cms.Blueprint` moduledoc "The `:archive` name
        collision"); `:archive`/`:restore`/`:archived` are now the E6 substrate
        actions. Archiving a Page cascades to archive its `Block`s at the same
        instant (`Samen.Scopes.Cms.CascadeArchive`); restoring a Page restores
        exactly the same-instant-archived blocks
        (`Samen.Scopes.Cms.CascadeRestore`) — a block archived independently
        stays archived (ADR-040 §5.4). Page only emits `:archived`/`:restored`
        (`<Page>.Archival`, issue #96 D3); the cascades are Block's listeners.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true,
          archival_signals: unquote(signals_mod),
          versioned: :snapshot

        # Where the text stands is the admin's step (Samen.Transformers.SuiteWriteRights).
        samen do
          owned_fields(status: [:publish, :unpublish, :mark_archived], published_at: [:publish, :unpublish])
        end

        resource do
          description(
            "A page of an organization's website, written as a draft and then published by an admin. Archiving it archives its blocks too. Every change is kept as a version. Changing its text once published needs the admin role. Writes need the member role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["web page"])
        end

        postgres do
          table("#{unquote(abbrev)}_page")
          repo(unquote(repo))
        end

        attributes do
          attribute(:title, :string, public?: true, allow_nil?: false,
            description: "Title of the page; required."
          )
          attribute(:slug, :string, public?: true,
            description: "The part of the web address that names the page, such as pricing. Samen does not check that it is unique."
          )
          attribute(:body, :string, public?: true,
            description: "Text of the page."
          )
          attribute(:status, :atom,
            public?: true,
            default: :draft,
            constraints: [one_of: [:draft, :published, :archived]],
            description: "Where the page stands, draft by default. The publish action sets published together with published_at; archived here is a state of the text, apart from archiving the row."
          )
          attribute(:published_at, :utc_datetime, public?: true,
            description: "When the page was published, filled by the publish action."
          )
          attribute(:custom, :map, public?: true)
        end

        relationships do
          # The page ▸cascade block composition (ADR-040 §5.4). Inverse of
          # Block's `belongs_to :page`.
          has_many :blocks, unquote(block_mod) do
            description("The blocks of the page; they are archived and restored with it.")
            public?(true)
            destination_attribute(:page_id)
          end
        end

        changes do
          change({Samen.Scopes.Cms.PublishedVisibility, fields: [:title, :slug, :body]}, on: [:update])
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          # Publish: admin-gated. Sets status to :published and records published_at.
          # require_atomic?: false forces non-bulk (row-by-row) execution so the
          # Ash Policy Authorizer evaluates FilterChecks in-memory (not as SQL).
          # Without this, AshPostgres attempts to include error(Placeholder) in the
          # SQL WHERE clause for forbid_unless(FilterCheck) — unsupported by the
          # data layer.
          update :publish do
            require_atomic?(false)
            argument(:published_at, :utc_datetime, default: &DateTime.utc_now/0)

            change(set_attribute(:status, :published))
            change(set_attribute(:published_at, arg(:published_at)))
          end

          # Back to a draft, so off the public pages; the moment it was published is cleared with it.
          update :unpublish do
            require_atomic?(false)
            accept([])
            change(set_attribute(:status, :draft))
            change(set_attribute(:published_at, nil))
          end

          # Content-status transition (status -> :archived). Renamed from
          # `:archive` — that name is now the E6 substrate's soft-destroy
          # action (`archivable: true` above). See blueprint moduledoc.
          update :mark_archived do
            require_atomic?(false)
            change(set_attribute(:status, :archived))
          end
        end

        policies do
          # Read is only org-scoped (any member can read pages).
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # Create and destroy: org-scoped; the member role is the floor of every suite resource.
          policy action_type([:create, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end

          # The default :update action (updating title, body, etc.) — any member while it is a draft; the text of a published
          # page is an admin's (Samen.Scopes.Cms.PublishedVisibility).
          policy action(:update) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end

          # Publish and mark_archived require admin+. With require_atomic?: false
          # on the actions, policy checks run in-memory (not SQL), so
          # forbid_unless(OrgScope) works correctly here.
          policy action([:publish, :unpublish, :mark_archived]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end

          # :restore (E6 substrate) carries the same posture as the default
          # :update it mediates (ADR-040 §5.2: "archive/restore carry the
          # same policy posture as the destroy/update they mediate") —
          # org-scoped, any member. Needs an explicit policy because Ash
          # policy `action/1` matches by NAME, not type, and `:restore` is a
          # different name from `:update` (same `:update` action TYPE).
          # `:archive` needs no separate policy: it is `destroy`-typed and
          # already covered by the `action_type([:create, :destroy])` block
          # above, matching the destroy posture it mediates.
          policy action(:restore) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Post — a blog post. Org-scoped. No PII.
  # Same draft → publish workflow as Page.
  # ---------------------------------------------------------------------------
  defmacro define_post(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        CMS.Post — a blog post (doc scope table `post`). Org-scoped. No PII.

        Carries a draft→publish workflow via the `status` bounded enum:
        `:draft | :published | :archived`. Publish is admin-gated.

        ## Content history (ADR-040 §6.5, T119)

        `versioned: :snapshot` (E7 audit-on-write): every tracked write records a full-row
        `Post.Version` snapshot automatically (ash_paper_trail). History is read from
        `<Module>.Version`; the bespoke `ContentVersion` is retired (§6.5).

        Free-text fields (`title`, `body`, `excerpt`) are deliberately classified
        as non-PII (authored content).

        ## Soft-delete (ADR-040 §5.9, T37b)

        Archivable. No declared cascade (§5.4 default no-cascade — `seo_meta`
        rows referencing an archived Post stay live, per the belongs_to
        relationship-load leak red test). The pre-existing content-status
        transition is `:mark_archived` (renamed from `:archive` — see
        `Samen.Scopes.Cms.Blueprint` moduledoc).

        ## `visibility` — the helpdesk knowledge-base reuse seam (T78, spec §I5)

        `Post` doubles as the helpdesk KB article resource ("no parallel article
        resource" done-criterion): `visibility` (`:internal | :public`, default
        `:internal`) distinguishes an agent-only article from one deflectable to
        the unauthenticated tenant portal. A post is portal-visible ONLY when
        BOTH `status == :published` AND `visibility == :public` — the `:read_public`
        action below bakes both conditions into its action-level `filter` (never
        removable by a caller's own query, unlike a policy-level FilterCheck a
        second matching policy could weaken) plus an explicit `org_id` argument
        (the portal has no authenticated actor to scope by). An internal article
        (any status) stays reachable ONLY through the default org-scoped `:read`
        (agents), never through `:read_public`.

        `embeddable: [:title, :body]` (ADR-043 §7.2, D3) opts every Post into the
        AI-plane semantic-search index (`Samen.AI.Embeddings`) — the retrieval
        mechanism for composer suggestion + deflection. Both fields are already
        classified non-PII (authored content, see the blueprint moduledoc), so
        the deny-by-default embeddable allowlist is satisfied honestly. The
        vector index is CANDIDATE RETRIEVAL ONLY — every consumer re-verifies a
        hit's source record against the caller's own scoped read action
        (`:read_public` for the portal, the default `:read` for agents) before
        ever rendering it, so a stale/over-broad vector can never surface
        content the reader is not otherwise authorized to see.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true,
          versioned: :snapshot,
          embeddable: [:title, :body]

        # Where the text stands is the admin's step (Samen.Transformers.SuiteWriteRights).
        samen do
          owned_fields(status: [:publish, :unpublish, :mark_archived], published_at: [:publish, :unpublish])
          open_reads(read_public: "the public help pages have no actor; the action returns published, public posts of one organization")
        end

        resource do
          description(
            "An article: a blog post, or one of the help centre. Texts are searched by meaning where the app uses it. Archivable. Every change is kept as a version. Publishing it, or changing its published text, needs the admin role. Writes need the member role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["article", "blog post", "help article"])
        end

        postgres do
          table("#{unquote(abbrev)}_post")
          repo(unquote(repo))
        end

        attributes do
          attribute(:title, :string, public?: true, allow_nil?: false,
            description: "Title of the article; required."
          )
          attribute(:slug, :string, public?: true,
            description: "The part of the web address that names the article. Samen does not check that it is unique."
          )
          attribute(:body, :string, public?: true,
            description: "Text of the article."
          )
          attribute(:excerpt, :string, public?: true,
            description: "Short version of the article for lists."
          )
          attribute(:status, :atom,
            public?: true,
            default: :draft,
            constraints: [one_of: [:draft, :published, :archived]],
            description: "Where the article stands, draft by default. The publish action sets published together with published_at; archived here is a state of the text, apart from archiving the row."
          )
          attribute(:published_at, :utc_datetime, public?: true,
            description: "When the article was published, filled by the publish action."
          )
          attribute(:custom, :map, public?: true)
          # T78 (spec §I5) — the KB reuse seam. See moduledoc.
          attribute(:visibility, :atom,
            public?: true,
            default: :internal,
            constraints: [one_of: [:internal, :public]],
            description: "Who the article is for, internal by default. The public help pages show an article only when it is public and published."
          )
        end

        changes do
          change({Samen.Scopes.Cms.PublishedVisibility, fields: [:title, :slug, :body, :excerpt, :visibility]}, on: [:update])
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          update :publish do
            require_atomic?(false)
            argument(:published_at, :utc_datetime, default: &DateTime.utc_now/0)
            change(set_attribute(:status, :published))
            change(set_attribute(:published_at, arg(:published_at)))
          end

          # Back to a draft, so off the public pages; the moment it was published is cleared with it.
          update :unpublish do
            require_atomic?(false)
            accept([])
            change(set_attribute(:status, :draft))
            change(set_attribute(:published_at, nil))
          end

          # Content-status transition. Renamed from `:archive` — that name is
          # now the E6 substrate's soft-destroy action (`archivable: true`
          # above). See blueprint moduledoc "The `:archive` name collision".
          update :mark_archived do
            require_atomic?(false)
            change(set_attribute(:status, :archived))
          end

          # T78 (spec §I5) — the UNAUTHENTICATED tenant-portal read. `org_id` is
          # an explicit argument (never an actor — the portal has no session),
          # and BOTH the published-status and public-visibility conditions are
          # baked into the action's own preparation filter (composed with AND,
          # never overridable by a caller's query). `Samen.Scopes.Cms.
          # PublicPostFilter` (a plain top-level module, not inlined here) is
          # the fix for the inline-`expr` hygiene-capture bug the Identity
          # blueprint's `OrgIsSelf` moduledoc already documents: an `expr(...)`
          # written directly inside THIS macro's `quote do` is hygiene-captured
          # to `Samen.Scopes.Cms.Blueprint`'s own context, not the generated
          # resource's — `undefined variable "org_id"` at compile time. See
          # moduledoc.
          read :read_public do
            argument(:org_id, :uuid, allow_nil?: false)
            prepare(Samen.Scopes.Cms.PublicPostFilter)
          end
        end

        policies do
          # T78 (spec §I5) — `:read_public` has NO actor (the unauthenticated
          # portal). A `bypass` (not a `policy`) is REQUIRED, and MUST be
          # declared BEFORE the generic `policy action_type(:read)` block below
          # (the `Samen.Scopes.Automation.Blueprint` `:dispatch_due`/`:scan_due`
          # precedent — Ash's policy engine evaluates top-to-bottom and a
          # regular `policy` block that FAILS can decide the whole request
          # forbidden before a LATER bypass is ever reached; declared first, the
          # bypass's own PASS short-circuits immediately, skipping every policy
          # below it entirely — verified live: declaring this bypass AFTER the
          # generic read policy left `:read_public` permanently forbidden
          # despite the bypass matching). `:read_public` is still
          # `action_type(:read)`, so the generic read policy would otherwise
          # ALSO match and AND its actor-derived `OrgScope` filter in — an
          # actor-less caller would then see ZERO rows regardless of the
          # action's own filter, silently defeating the portal. Safe because
          # the action's own baked-in preparation filter (`PublicPostFilter`,
          # above) already does 100% of the scoping — `always()` here grants
          # nothing beyond what that filter allows.
          bypass action(:read_public) do
            description("open: the public portal has no actor; the action itself returns only published, public posts of one org")
            authorize_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end

          policy action(:update) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end

          policy action([:publish, :unpublish, :mark_archived]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end

          # :restore — see Page's identical policy for the full rationale.
          policy action(:restore) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Block — a reusable content block / component. Org-scoped. No PII.
  # Belongs to a Page (nullable FK).
  # ---------------------------------------------------------------------------
  defmacro define_block(module, otp_app, domain, repo, abbrev, page_mod) do
    page_signals = Module.concat(Macro.expand(page_mod, __CALLER__), Archival)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        CMS.Block — a reusable content block (doc scope table `block`). Org-scoped.
        No PII. A block carries a `block_type` (e.g. hero, callout, testimonial) and
        a `content` map (JSON bag). Blocks may be associated with a page (nullable FK).

        Free-text `content` JSON blob is authored CMS output — not PII.

        ## Soft-delete (ADR-040 §5.9, T37b)

        Archivable — and the CASCADE TARGET of `page ▸cascade block` (§5.4):
        archiving a Page cascades to archive its Blocks at the same instant
        (`Samen.Scopes.Cms.CascadeArchive`, a listener of the page's
        `:archived` signal, issue #96 D3); a Block can
        also be archived independently of its page, in which case a later
        restore of the page does NOT restore it (the same-instant match,
        `Samen.Scopes.Cms.CascadeRestore`).

        ## Content history (ADR-040 §6.5, T119)

        `versioned: :snapshot` (E7): every tracked write records a full-row
        `Block.Version` snapshot; history is read from `<Module>.Version`.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true,
          versioned: :snapshot

        resource do
          description(
            "A piece of content, such as a hero or a quote, on a page or for use on several. Archivable, on its own or with its page. Every change is kept as a version. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["content block"])
        end

        postgres do
          table("#{unquote(abbrev)}_block")
          repo(unquote(repo))
        end

        attributes do
          attribute(:name, :string, public?: true, allow_nil?: false,
            description: "Name editors find the block by; required."
          )
          attribute(:block_type, :atom,
            public?: true,
            default: :generic,
            constraints: [one_of: [:hero, :callout, :testimonial, :richtext, :image, :video, :generic]],
            description: "What kind of piece it is, generic by default; it decides what content holds."
          )
          # JSON bag for block content — authored CMS fragment, not PII.
          attribute(:content, :map, public?: true,
            description: "The content itself, as a map whose keys follow from the kind of block."
          )
          attribute(:position, :integer, public?: true, default: 0,
            description: "Order number of the block on its page, 0 by default."
          )
          attribute(:enabled, :boolean, public?: true, default: true,
            description: "Whether the block is to be shown, true by default."
          )
        end

        relationships do
          belongs_to :page, unquote(page_mod) do
            description("The page the block is on, empty for one that is on none; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end
        end

        # F3.5 same-org FK: a block may only reference a same-org page.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:page]})
        end

        # The page ▸ block cascade (§5.4), both directions, as listeners of the
        # page's archival signals (issue #96 D3).
        signals_in do
          from unquote(page_signals) do
            on(:archived, :cascade_page_archived)
            on(:restored, :cascade_page_restored)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          action :cascade_page_archived do
            argument(:signal, unquote(Module.concat(page_signals, Archived)), allow_nil?: false)
            run(Samen.Scopes.Cms.CascadeArchive)
          end

          action :cascade_page_restored do
            argument(:signal, unquote(Module.concat(page_signals, Restored)), allow_nil?: false)
            run(Samen.Scopes.Cms.CascadeRestore)
          end
        end

        policies do
          # The cascade listeners run as the actor who archived/restored the page,
          # whose page write was already authorized; they are reachable ONLY as
          # listeners of that signal, never called directly.
          bypass action(:cascade_page_archived) do
            authorize_if(signal_in(unquote(page_signals), :archived))
          end

          bypass action(:cascade_page_restored) do
            authorize_if(signal_in(unquote(page_signals), :restored))
          end

          # Split read-only / write, matching the scope-authoring template idiom
          # (F3.4): reads are org-scoped; writes additionally require admin+.
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # Block create/update/destroy requires admin+.
          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Media — a media asset. Org-scoped. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_media(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        CMS.Media — a media asset (doc scope table `media`). Org-scoped. No PII.

        Stores metadata for uploaded assets (images, videos, documents). The actual
        binary is stored externally (S3/equivalent); `storage_key` is the opaque
        reference. `alt_text` is authored accessibility text — not PII.

        ## Soft-delete (ADR-040 §5.9, T37b)

        Archivable. No cascade (§5.4 default — Media is a standalone asset,
        not a composition child of any other CMS resource in this scope).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "An image, video, sound or document used on the website, as a description of a file that is stored elsewhere. Archivable. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["media asset"])
          field(:size_bytes, units: "bytes")
        end

        postgres do
          table("#{unquote(abbrev)}_media")
          repo(unquote(repo))
        end

        attributes do
          attribute(:file_name, :string, public?: true, allow_nil?: false,
            description: "Name of the file; required."
          )
          attribute(:content_type, :string, public?: true,
            description: "MIME type of the file, such as image/png, as the app states it."
          )
          attribute(:size_bytes, :integer, public?: true,
            description: "Size of the file, as the app states it."
          )
          # Opaque external storage reference — not PII.
          attribute(:storage_key, :string, public?: true,
            description: "Where the file is stored, an opaque reference the app sets. Uploads that go through Samen.Files are in the files table instead."
          )
          # Authored accessibility text — not PII (deliberate non-PII classification).
          attribute(:alt_text, :string, public?: true,
            description: "Text that says what the picture shows, for readers who cannot see it."
          )
          attribute(:media_type, :atom,
            public?: true,
            default: :image,
            constraints: [one_of: [:image, :video, :document, :audio]],
            description: "What kind of file it is, image by default."
          )
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Navigation — Tier-0 config rows (nav items per org). Org-scoped. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_navigation(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        CMS.Navigation — Tier-0 config rows (doc scope table `navigation`).
        One row per navigation item per org (e.g. main menu entry, footer link).
        Admins bend the nav catalog without forking the product.

        `label` is authored navigation text — not PII. `nav_type` (main/footer/
        sidebar) identifies the navigation tree the item belongs to.

        ## Soft-delete (ADR-040 §5.9, T37b)

        Archivable. No cascade (§5.4 default).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "One entry of a menu of the website, with its text and link. Archivable. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["menu item"])
        end

        postgres do
          table("#{unquote(abbrev)}_navigation")
          repo(unquote(repo))
        end

        attributes do
          attribute(:label, :string, public?: true, allow_nil?: false,
            description: "Text of the entry; required."
          )
          attribute(:url, :string, public?: true,
            description: "Address the entry leads to."
          )
          attribute(:nav_type, :atom,
            public?: true,
            default: :main,
            constraints: [one_of: [:main, :footer, :sidebar, :utility]],
            description: "Which menu the entry is in, main by default."
          )
          attribute(:position, :integer, public?: true, default: 0,
            description: "Order number of the entry in its menu, 0 by default."
          )
          attribute(:enabled, :boolean, public?: true, default: true,
            description: "Whether the entry is to be shown, true by default."
          )
          attribute(:target, :atom,
            public?: true,
            default: :self,
            constraints: [one_of: [:self, :blank]],
            description: "Whether the link opens in the same window, which is the default, or in a new one."
          )
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          # Navigation is Tier-0 config: anyone can read (tenant nav is public data),
          # but only admins can write.
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # SeoMeta — SEO metadata for a page or post. Org-scoped. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_seo_meta(module, otp_app, domain, repo, abbrev, page_mod, post_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        CMS.SeoMeta — SEO metadata (doc scope table `seo_meta`). Org-scoped. No PII.

        Attaches search-engine metadata to a page or post. At most one `seo_meta`
        row per `(org_id, page_id)` or `(org_id, post_id)`.

        `description` is authored marketing copy — not PII. This is the field most
        likely to prompt a `pii_classify` review question (free-text "description"
        fields COULD contain names in hand-rolled apps). Its classification as
        non-PII is deliberate and explicitly registered via `Samen.NonPii.register/1`
        (see `Demo.CmsScope.NonPiiSetup`) with distinct-reviewer sign-off, proving
        the mask-unknown-by-default discipline: the field was consciously evaluated
        and cleared, not silently assumed safe.

        ## Soft-delete (ADR-040 §5.9, T37b)

        Archivable. No cascade FROM its `page`/`post` belongs_to relationships
        (§5.4 default no-cascade): an archived page/post leaves its `seo_meta`
        row live, but the `page`/`post` relationship load correctly resolves
        to `nil` for the archived side (the read-preparation leak surface
        every adopting scope red-tests, §5.5) — SeoMeta is the leak-test
        fixture for this scope (two independent belongs_to consumers).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "What search engines and link previews show for a page or an article. Archivable; it stays when its page or article is archived. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["search engine settings"])
        end

        postgres do
          table("#{unquote(abbrev)}_seo_meta")
          repo(unquote(repo))
        end

        attributes do
          attribute(:meta_title, :string, public?: true,
            description: "Title for search results, when it differs from the title of the page."
          )
          # Authored marketing copy: explicitly classified non-PII (see moduledoc).
          attribute(:description, :string, public?: true,
            description: "Text for search results below the title."
          )
          attribute(:canonical_url, :string, public?: true,
            description: "The one address search engines should list when the same text has several."
          )
          attribute(:og_title, :string, public?: true,
            description: "Title in the preview of a shared link."
          )
          attribute(:og_description, :string, public?: true,
            description: "Text in the preview of a shared link."
          )
          attribute(:no_index, :boolean, public?: true, default: false,
            description: "Asks search engines not to list the page, false by default."
          )
          attribute(:no_follow, :boolean, public?: true, default: false,
            description: "Asks search engines not to follow the links on the page, false by default."
          )
        end

        relationships do
          belongs_to :page, unquote(page_mod) do
            description("The page it is about, empty when it is about an article; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end

          belongs_to :post, unquote(post_mod) do
            description("The article it is about, empty when it is about a page; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end
        end

        # F3.5 same-org FK: seo_meta may only reference a same-org page/post.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:page, :post]})
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end
end
