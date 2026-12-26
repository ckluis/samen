defmodule Demo.CmsScopePolicyMatrixTest do
  @moduledoc """
  The CMS scope org-scope + RBAC policy matrix (T3.5). Exercises the REAL
  mounted CMS resources against the REAL Postgres, through the REAL Ash policy
  authorizer.

  Covers:
    * cross-org read denied (org-scope FilterCheck) — a property test over many
      org pairs (the `cross-org read denied` red path);
    * cross-org write denied;
    * org-less actor sees zero rows (fail closed);
    * positive cases (an actor sees + writes its OWN org's rows);
    * admin-gate on publish (draft→publish workflow);
    * member cannot publish (RBAC red path);
    * Tier-0 config rows (Navigation) — admin-gated writes;
    * E7 content history (`versioned: :snapshot`) — a page/post/block write records a
      `<Resource>.Version` row automatically, org-scoped and cross-org invisible;
    * PII — no vault-routed PII in this scope (all fields non-PII).
  """
  use Demo.DataCase, async: false
  use ExUnitProperties

  alias Samen.Scopes.Cms.{Page, Post, Block, Media, Navigation, SeoMeta}
  alias Samen.Scopes.Identity.{Org, User}

  # --- helpers ---------------------------------------------------------------

  defp mk_org(name) do
    {:ok, org} =
      Org |> Ash.Changeset.for_create(:create, %{name: name}) |> Ash.create(authorize?: false)
    org
  end

  defp mk_actor(org_id, role \\ :member) do
    {:ok, user} =
      User
      |> Ash.Changeset.for_create(:create, %{
        handle: "cms-actor-#{:rand.uniform(999_999)}",
        org_id: org_id,
        full_name: %{first: "CMS", last: "Actor"},
        emails: ["cms#{:rand.uniform(999_999)}@example.com"]
      })
      |> Ash.create(authorize?: false)

    Samen.Scope.new(%{id: user.id, org_id: org_id, role: role})
  end

  defp mk_page(org_id, title) do
    {:ok, page} =
      Page
      |> Ash.Changeset.for_create(:create, %{
        title: title,
        slug: "page-#{:rand.uniform(999_999)}",
        body: "Page body content.",
        org_id: org_id
      })
      |> Ash.create(authorize?: false)
    page
  end

  defp mk_post(org_id, title) do
    {:ok, post} =
      Post
      |> Ash.Changeset.for_create(:create, %{
        title: title,
        slug: "post-#{:rand.uniform(999_999)}",
        body: "Post body content.",
        org_id: org_id
      })
      |> Ash.create(authorize?: false)
    post
  end

  defp mk_navigation(org_id) do
    {:ok, nav} =
      Navigation
      |> Ash.Changeset.for_create(:create, %{
        label: "Home",
        url: "/",
        nav_type: :main,
        org_id: org_id
      })
      |> Ash.create(authorize?: false)
    nav
  end

  # Read the E7 version rows for an org (tenant-plane, org-scoped read).
  defp page_versions(actor) do
    Page.Version
    |> Ash.Query.select([:id, :version_source_id, :org_id])
    |> Ash.read(actor: actor, authorize?: true)
  end

  # =========================================================================
  # Cross-org read denial — org-scope FilterCheck. PROPERTY test.
  # =========================================================================

  property "an actor scoped to org A never reads another org's pages (cross-org read denied)" do
    check all(
            name_a <- string(:alphanumeric, min_length: 1, max_length: 8),
            name_b <- string(:alphanumeric, min_length: 1, max_length: 8),
            max_runs: 20
          ) do
      org_a = mk_org("cms-pA-" <> name_a)
      org_b = mk_org("cms-pB-" <> name_b)

      scope_a = mk_actor(org_a.id)
      mk_page(org_b.id, "B-Page")

      query = Page |> Ash.Query.select([:id, :org_id])
      {:ok, seen} = Ash.read(query, actor: scope_a.actor, authorize?: true)
      seen_orgs = seen |> Enum.map(& &1.org_id) |> Enum.uniq()

      # Org B's pages are invisible (filtered, not just forbidden).
      refute org_b.id in seen_orgs
    end
  end

  property "an actor scoped to org A never reads another org's posts (cross-org read denied)" do
    check all(
            name_a <- string(:alphanumeric, min_length: 1, max_length: 6),
            name_b <- string(:alphanumeric, min_length: 1, max_length: 6),
            max_runs: 20
          ) do
      org_a = mk_org("cms-ptA-" <> name_a)
      org_b = mk_org("cms-ptB-" <> name_b)

      scope_a = mk_actor(org_a.id)
      mk_post(org_b.id, "B-Post")

      query = Post |> Ash.Query.select([:id, :org_id])
      {:ok, seen} = Ash.read(query, actor: scope_a.actor, authorize?: true)
      seen_orgs = seen |> Enum.map(& &1.org_id) |> Enum.uniq()

      refute org_b.id in seen_orgs
    end
  end

  # =========================================================================
  # Cross-org WRITE denial.
  # =========================================================================

  test "an actor cannot update a foreign org's page (cross-org write denied)" do
    org_a = mk_org("cms-wa-page")
    org_b = mk_org("cms-wb-page")

    scope_a = mk_actor(org_a.id, :member)
    page_b = mk_page(org_b.id, "ForeignPage")

    result =
      page_b
      |> Ash.Changeset.for_update(:update, %{body: "tampered"})
      |> Ash.update(actor: scope_a.actor, authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} = result
  end

  # =========================================================================
  # Org-less actor — fail closed.
  # =========================================================================

  test "an org-less actor sees zero CMS rows (fail closed)" do
    org = mk_org("cms-orgless")
    mk_page(org.id, "AcmePage")

    orgless_actor = %{id: "nobody", org_id: nil, role: :member}

    case Ash.read(Page, actor: orgless_actor, authorize?: true) do
      {:ok, seen} -> assert seen == []
      {:error, %Ash.Error.Forbidden{}} -> assert true
    end
  end

  # =========================================================================
  # Positive cases — an actor DOES see + write its OWN org's rows.
  # =========================================================================

  test "an actor sees its own org's page (positive read case)" do
    org = mk_org("cms-self-read")
    scope = mk_actor(org.id, :member)
    mk_page(org.id, "OwnPage")

    query = Page |> Ash.Query.select([:id, :org_id])
    {:ok, seen} = Ash.read(query, actor: scope.actor, authorize?: true)
    assert length(seen) >= 1
    assert hd(seen).org_id == org.id
  end

  test "a member actor CAN update its own org's page (positive write case)" do
    org = mk_org("cms-self-write")
    scope = mk_actor(org.id, :member)
    page = mk_page(org.id, "OwnPage")

    assert {:ok, updated} =
             page
             |> Ash.Changeset.for_update(:update, %{body: "updated body"})
             |> Ash.update(actor: scope.actor, authorize?: true)

    assert updated.body == "updated body"
  end

  # =========================================================================
  # Draft → publish workflow. Admin-gated publish.
  # =========================================================================

  test "a page starts in :draft status" do
    org = mk_org("cms-draft")
    page = mk_page(org.id, "Draft Page")
    assert page.status == :draft
  end

  test "an admin can publish a page (draft→publish workflow)" do
    org = mk_org("cms-publish")
    admin_scope = mk_actor(org.id, :admin)
    page = mk_page(org.id, "To Publish")

    assert {:ok, published} =
             page
             |> Ash.Changeset.for_update(:publish, %{})
             |> Ash.update(actor: admin_scope.actor, authorize?: true)

    assert published.status == :published
    assert published.published_at != nil
  end

  test "a member cannot publish a page (admin-gate RBAC red path)" do
    org = mk_org("cms-member-publish")
    member_scope = mk_actor(org.id, :member)
    page = mk_page(org.id, "To Publish By Member")

    result =
      page
      |> Ash.Changeset.for_update(:publish, %{})
      |> Ash.update(actor: member_scope.actor, authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} = result
  end

  # NOTE: `:archive` was renamed to `:mark_archived` (T37b, ADR-040 §5.9) — the
  # E6 soft-delete substrate now owns the `:archive` name (a real soft-destroy,
  # `archived_at`). This is the pre-existing content-status transition
  # (`status` -> `:archived`), unrelated to soft-delete; see
  # `Samen.Scopes.Cms.Blueprint` moduledoc "The `:archive` name collision".
  test "an admin can mark a page's content-status archived" do
    org = mk_org("cms-archive")
    admin_scope = mk_actor(org.id, :admin)
    page = mk_page(org.id, "To Archive")

    assert {:ok, archived} =
             page
             |> Ash.Changeset.for_update(:mark_archived, %{})
             |> Ash.update(actor: admin_scope.actor, authorize?: true)

    assert archived.status == :archived
  end

  test "a member cannot mark a page's content-status archived (admin-gate RBAC red path)" do
    org = mk_org("cms-member-archive")
    member_scope = mk_actor(org.id, :member)
    page = mk_page(org.id, "To Archive By Member")

    result =
      page
      |> Ash.Changeset.for_update(:mark_archived, %{})
      |> Ash.update(actor: member_scope.actor, authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} = result
  end

  # =========================================================================
  # Post: same workflow as Page.
  # =========================================================================

  test "an admin can publish a post" do
    org = mk_org("cms-post-publish")
    admin_scope = mk_actor(org.id, :admin)
    post = mk_post(org.id, "To Publish Post")

    assert {:ok, published} =
             post
             |> Ash.Changeset.for_update(:publish, %{})
             |> Ash.update(actor: admin_scope.actor, authorize?: true)

    assert published.status == :published
  end

  test "a member cannot publish a post (admin-gate RBAC red path)" do
    org = mk_org("cms-post-member-pub")
    member_scope = mk_actor(org.id, :member)
    post = mk_post(org.id, "Member Cannot Publish")

    result =
      post
      |> Ash.Changeset.for_update(:publish, %{})
      |> Ash.update(actor: member_scope.actor, authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} = result
  end

  # =========================================================================
  # Navigation: Tier-0 config rows — admin-gated writes.
  # =========================================================================

  test "a member cannot create a navigation item (admin-gate)" do
    org = mk_org("cms-nav-member-gate")
    member_scope = mk_actor(org.id, :member)

    result =
      Navigation
      |> Ash.Changeset.for_create(:create, %{
        label: "Hacked Nav",
        url: "/hacked",
        org_id: org.id
      })
      |> Ash.create(actor: member_scope.actor, authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} = result
  end

  test "an admin can create a navigation item (Tier-0 config row)" do
    org = mk_org("cms-nav-admin")
    admin_scope = mk_actor(org.id, :admin)

    assert {:ok, nav} =
             Navigation
             |> Ash.Changeset.for_create(:create, %{
               label: "Home",
               url: "/",
               nav_type: :main,
               org_id: org.id
             })
             |> Ash.create(actor: admin_scope.actor, authorize?: true)

    assert nav.label == "Home"
    assert nav.nav_type == :main
  end

  test "navigation items are org-scoped (cross-org navigation denied)" do
    org_a = mk_org("cms-nav-xa")
    org_b = mk_org("cms-nav-xb")
    scope_a = mk_actor(org_a.id, :admin)
    mk_navigation(org_b.id)

    query = Navigation |> Ash.Query.select([:id, :org_id])
    {:ok, seen} = Ash.read(query, actor: scope_a.actor, authorize?: true)
    seen_orgs = seen |> Enum.map(& &1.org_id) |> Enum.uniq()
    refute org_b.id in seen_orgs
  end

  # =========================================================================
  # E7 content history (ADR-040 §6.5, T119): `versioned: :snapshot` replaces the
  # retired bespoke ContentVersion. A page/post/block write records a
  # `<Resource>.Version` row AUTOMATICALLY — no caller invokes it — and version
  # history is OrgScope-bounded (§6.2).
  # =========================================================================

  test "a page write records a Page.Version row automatically (E7), read org-scoped" do
    org = mk_org("cms-version-read")
    admin_scope = mk_actor(org.id, :admin)
    page = mk_page(org.id, "Versioned Page")

    # No manual create_version call — E7 versioned the create by construction.
    {:ok, versions} = page_versions(admin_scope.actor)
    assert length(versions) >= 1
    assert Enum.any?(versions, &(&1.version_source_id == page.id))
  end

  test "an update records a second version (full-row :snapshot), history accrues" do
    org = mk_org("cms-version-accrue")
    admin_scope = mk_actor(org.id, :admin)
    page = mk_page(org.id, "Accruing Page")

    page
    |> Ash.Changeset.for_update(:update, %{body: "edited body"})
    |> Ash.update!(authorize?: false)

    {:ok, versions} = page_versions(admin_scope.actor)
    mine = Enum.filter(versions, &(&1.version_source_id == page.id))
    assert length(mine) == 2, "create + update each recorded a Page.Version snapshot"
  end

  test "Page.Version history is cross-org invisible (§6.2 OrgScope)" do
    org_a = mk_org("cms-ver-xa")
    org_b = mk_org("cms-ver-xb")
    scope_a = mk_actor(org_a.id, :admin)
    _page_b = mk_page(org_b.id, "B Page")

    {:ok, seen} = page_versions(scope_a.actor)
    seen_orgs = seen |> Enum.map(& &1.org_id) |> Enum.uniq()
    refute org_b.id in seen_orgs, "operator of org A must not see org B's version rows"
  end

  test "the archive (:archive) of a page is itself a recorded version (§6.4)" do
    org = mk_org("cms-ver-archive")
    admin_scope = mk_actor(org.id, :admin)
    page = mk_page(org.id, "To Archive")

    {:ok, _} = Samen.Archival.archive(page, actor: admin_scope.actor)

    {:ok, versions} = page_versions(admin_scope.actor)
    mine = Enum.filter(versions, &(&1.version_source_id == page.id))
    assert length(mine) >= 2, "create + archive each recorded a Page.Version snapshot"
  end

  # =========================================================================
  # Smoke: blocks, media, seo_meta are all org-scoped.
  # =========================================================================

  test "blocks, media, seo_meta are org-scoped (cross-org invisible)" do
    org_a = mk_org("cms-smoke-xa")
    org_b = mk_org("cms-smoke-xb")
    scope_a = mk_actor(org_a.id, :admin)

    page_b = mk_page(org_b.id, "Smoke Page B")

    {:ok, _block_b} =
      Block
      |> Ash.Changeset.for_create(:create, %{
        name: "BlockB",
        block_type: :hero,
        org_id: org_b.id,
        page_id: page_b.id
      })
      |> Ash.create(authorize?: false)

    {:ok, _media_b} =
      Media
      |> Ash.Changeset.for_create(:create, %{
        file_name: "secret.jpg",
        org_id: org_b.id
      })
      |> Ash.create(authorize?: false)

    {:ok, _seo_b} =
      SeoMeta
      |> Ash.Changeset.for_create(:create, %{
        meta_title: "B Meta",
        org_id: org_b.id,
        page_id: page_b.id
      })
      |> Ash.create(authorize?: false)

    {:ok, blocks} = Ash.read(Block, actor: scope_a.actor, authorize?: true)
    {:ok, medias} = Ash.read(Media, actor: scope_a.actor, authorize?: true)
    {:ok, seos} = Ash.read(SeoMeta, actor: scope_a.actor, authorize?: true)

    assert Enum.all?(blocks, fn r -> r.org_id == org_a.id end)
    assert Enum.all?(medias, fn r -> r.org_id == org_a.id end)
    assert Enum.all?(seos, fn r -> r.org_id == org_a.id end)
  end
end
