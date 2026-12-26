defmodule Demo.ContentCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the CMS, documents and work scopes, pinned to behaviour.

  Each test reads sentences from demo's live catalog (`Samen.AI.Catalog.schema/0`) and, next to them, runs the real action through
  the real policy stack on demo's mounted resources. If the code stops doing what a sentence says, the behaviour assertion fails; if
  the sentence is edited away from the behaviour, the wording assertion fails. Every RED step pairs with a CONTROL.
  """
  use Demo.DataCase, async: false

  require Ash.Query

  alias Samen.Scopes.Cms.{Block, Media, Navigation, Page, Post, SeoMeta}
  alias Samen.Scopes.Docs.{Doc, Note}
  alias Samen.Scopes.Work.{Project, Task}
  alias Samen.Archival
  alias Samen.AI.Catalog

  defp table(resource) do
    name = AshPostgres.DataLayer.Info.table(resource)
    Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))
  end

  defp field(resource, name), do: Enum.find(table(resource)["fields"], &(&1["logical_name"] == name))
  defp described(resource, name), do: field(resource, name)["description"]
  defp related(resource, name), do: Enum.find(table(resource)["relationships"], &(&1["name"] == name))["description"]
  defp resource_text(resource), do: table(resource)["description"]

  defp org, do: Ash.UUID.generate()
  defp actor(org_id, role), do: %{id: Ash.UUID.generate(), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}

  defp create(resource, attrs, actor, action \\ :create),
    do: resource |> Ash.Changeset.for_create(action, attrs, actor: actor) |> Ash.create(actor: actor)

  defp upd(record, attrs, actor, action \\ :update),
    do: record |> Ash.Changeset.for_update(action, attrs, actor: actor) |> Ash.update(actor: actor)

  defp mk!(resource, org_id, attrs) do
    assert {:ok, row} = create(resource, Map.put(attrs, :org_id, org_id), actor(org_id, :admin))
    row
  end

  defp ids(resource, actor), do: resource |> Ash.read!(actor: actor) |> Enum.map(& &1.id)

  test "every table, field and relationship of the CMS, documents and work scopes says what it holds" do
    for resource <- [Block, Block.Version, Media, Navigation, Page, Page.Version, Post, Post.Version, SeoMeta, Doc, Note, Project, Task] do
      assert is_binary(resource_text(resource)), "#{inspect(resource)} has no text"

      own = Enum.reject(table(resource)["fields"], &(&1["logical_name"] in ~w(id org_id custom inserted_at updated_at archived_at archived_by_id)))
      refs = for r <- Ash.Resource.Info.relationships(resource), do: to_string(r.source_attribute)
      assert own != []
      for f <- own, f["logical_name"] not in refs, do: assert(is_binary(f["description"]), "#{inspect(resource)}.#{f["logical_name"]} has no text")
      for r <- table(resource)["relationships"], r["name"] != "paper_trail_versions", do: assert(is_binary(r["description"]), "#{inspect(resource)}.#{r["name"]} has no text")
    end
  end

  test "Writes need the role each table names and stay in the organization" do
    a = org()
    b = org()

    for {resource, lowest, refused, attrs} <- [
          {Block, :admin, :member, %{name: "Hero"}},
          {Media, :admin, :member, %{file_name: "logo.png"}},
          {Navigation, :admin, :member, %{label: "Pricing"}},
          {SeoMeta, :admin, :member, %{meta_title: "Pricing"}},
          {Doc, :member, :viewer, %{title: "Plan"}},
          {Note, :member, :viewer, %{body: "Short"}},
          {Project, :member, :viewer, %{name: "Move"}},
          {Task, :member, :viewer, %{title: "Call"}},
          {Page, :member, :viewer, %{title: "Pricing"}},
          {Post, :member, :viewer, %{title: "News"}}
        ] do
      assert resource_text(resource) =~ sentence(lowest)
      attrs = Map.put(attrs, :org_id, a)
      # RED: the role below, and another organization; CONTROL: the lowest role that may
      assert {:error, %Ash.Error.Forbidden{}} = create(resource, attrs, actor(a, refused))
      assert {:error, _} = create(resource, attrs, actor(b, :admin))
      assert {:ok, row} = create(resource, attrs, actor(a, lowest))
      assert row.id in ids(resource, actor(a, :viewer))
      refute row.id in ids(resource, actor(b, :admin))
    end
  end

  defp sentence(:admin), do: "Writes need the admin role; reads are limited to the actor's own organization"
  defp sentence(:member), do: "Writes need the member role; reads are limited to the actor's own organization"

  test "Page and Post: publish sets the state and the time, and needs an admin; a draft is where both start" do
    a = org()

    for resource <- [Page, Post] do
      assert described(resource, "status") =~ "draft by default. The publish action sets published together with published_at"
      assert described(resource, "slug") =~ "Samen does not check that it is unique"
      row = mk!(resource, a, %{title: "Pricing", slug: "pricing"})
      assert %{status: :draft, published_at: nil} = row
      assert {:ok, _} = create(resource, %{org_id: a, title: "Twin", slug: "pricing"}, actor(a, :admin))
      assert {:error, %Ash.Error.Forbidden{}} = upd(row, %{}, actor(a, :member), :publish)
      assert {:ok, %{status: :published, published_at: %DateTime{}} = shown} = upd(row, %{}, actor(a, :admin), :publish)

      # RED: no create or update takes the state or the time, an admin's included
      for attrs <- [%{status: :published}, %{published_at: DateTime.utc_now()}] do
        assert {:error, %Ash.Error.Invalid{}} = create(resource, Map.merge(attrs, %{org_id: a, title: "x"}), actor(a, :admin))
        assert {:error, %Ash.Error.Invalid{}} = upd(row, attrs, actor(a, :admin))
      end

      # taking it back is an admin's too
      assert {:error, %Ash.Error.Forbidden{}} = upd(shown, %{}, actor(a, :member), :unpublish)
      assert {:ok, %{status: :draft, published_at: nil}} = upd(shown, %{}, actor(a, :admin), :unpublish)
    end
  end

  test "Post: who a published article is for is an admin's decision; a draft's is its writer's" do
    a = org()
    post = mk!(Post, a, %{title: "News"})
    assert {:ok, post} = upd(post, %{visibility: :public}, actor(a, :member))
    assert {:ok, post} = upd(post, %{visibility: :internal}, actor(a, :member))
    {:ok, shown} = upd(post, %{}, actor(a, :admin), :publish)

    # RED: also with a copy loaded while it was a draft; CONTROL: a field that is not shown, and an admin
    assert {:error, %Ash.Error.Invalid{}} = upd(shown, %{visibility: :public}, actor(a, :member))
    assert {:error, %Ash.Error.Invalid{}} = upd(post, %{visibility: :public}, actor(a, :member))
    assert {:ok, _} = upd(shown, %{custom: %{}}, actor(a, :member))
    assert {:ok, %{visibility: :public} = public} = upd(shown, %{visibility: :public}, actor(a, :admin))
    # the framework's own write has no person whose role could be asked for
    assert {:ok, %{visibility: :internal}} = public |> Ash.Changeset.for_update(:update, %{visibility: :internal}, authorize?: false) |> Ash.update()
  end

  test "Page and Post: the text of a published record is changed by an admin; a draft's, and one taken back, by its writer" do
    a = org()
    member = actor(a, :member)

    for {resource, fields} <- [{Page, [:title, :slug, :body]}, {Post, [:title, :slug, :body, :excerpt]}], field <- fields do
      assert resource_text(resource) =~ "published" and is_binary(described(resource, to_string(field)))
      row = mk!(resource, a, %{title: "Pricing", slug: "pricing"})
      assert {:ok, row} = upd(row, %{field => "first"}, member)
      {:ok, shown} = upd(row, %{}, actor(a, :admin), :publish)

      # RED: a member, also with a copy loaded before it was published; CONTROL: an admin, the same value again, and a draft
      for copy <- [shown, row] do
        assert {:error, %Ash.Error.Invalid{} = error} = upd(copy, %{field => "second"}, member), "#{inspect(resource)}.#{field}"
        assert Exception.message(error) =~ "of a published text is changed by an admin; or unpublish it first"
      end

      assert {:ok, shown} = upd(shown, %{field => "first"}, member)
      assert {:ok, shown} = upd(shown, %{field => "second"}, actor(a, :admin))
      {:ok, back} = upd(shown, %{}, actor(a, :admin), :unpublish)
      assert {:ok, %{^field => "third"}} = upd(back, %{field => "third"}, member)
    end
  end

  test "Post: the public read shows an article only when it is public and published" do
    assert described(Post, "visibility") =~ "internal by default. The public help pages show an article only when it is public and published"
    a = org()
    post = fn attrs -> mk!(Post, a, Map.put(attrs, :title, "News")) end

    publish = fn row ->
      {:ok, published} = upd(row, %{}, actor(a, :admin), :publish)
      published
    end

    shown = publish.(post.(%{visibility: :public}))
    draft = post.(%{visibility: :public})
    internal = publish.(post.(%{}))
    assert internal.visibility == :internal

    seen = Post |> Ash.Query.for_read(:read_public, %{org_id: a}) |> Ash.read!() |> Enum.map(& &1.id)
    # RED: neither half alone is enough; CONTROL: both are
    assert seen == [shown.id]
    refute draft.id in seen
  end

  test "Page: the archive action takes the blocks along, and restoring brings them back; the search settings stay" do
    assert resource_text(Page) =~ "Archiving it archives its blocks too"
    assert related(Page, "blocks") =~ "archived and restored with it"
    assert resource_text(SeoMeta) =~ "it stays when its page or article is archived"

    a = org()
    who = actor(a, :admin)
    page = mk!(Page, a, %{title: "Pricing"})
    block = mk!(Block, a, %{name: "Hero", page_id: page.id})
    loose = mk!(Block, a, %{name: "Footer"})
    seo = mk!(SeoMeta, a, %{meta_title: "Pricing", page_id: page.id})

    # a plain destroy does the same as the archive action
    for archive <- [&Archival.archive/2, &Ash.destroy(&1, Keyword.put(&2, :return_destroyed?, true))] do
      {:ok, _} = page |> archive.(actor: who)
      assert ids(Block, who) == [loose.id]
      assert ids(SeoMeta, who) == [seo.id]
      {:ok, _} = Page |> Ash.Query.for_read(:archived) |> Ash.read_one!(actor: who) |> Archival.restore(actor: who)
      assert block.id in ids(Block, who)
    end
  end

  test "a version is written for every change of a page, an article and a block, the archive included" do
    a = org()
    who = actor(a, :admin)

    for {resource, first, second} <- [{Page, %{title: "A"}, %{title: "B"}}, {Post, %{title: "A"}, %{title: "B"}}, {Block, %{name: "A"}, %{name: "B"}}] do
      version = Module.concat(resource, Version)
      assert resource_text(resource) =~ "Every change is kept as a version"
      assert resource_text(version) =~ "one row for each create, update, archive and delete"
      assert described(version, "version_action_type") =~ "archiving counts as a destroy"
      assert described(version, "version_source_id") || related(version, "version_source") =~ "The record whose history this is"

      {:ok, row} = resource |> mk!(a, first) |> upd(second, who)
      {:ok, _} = Archival.archive(row, actor: who)
      history = version |> Ash.Query.filter(version_source_id == ^row.id) |> Ash.Query.sort(:version_inserted_at) |> Ash.read!(actor: actor(a, :viewer))
      assert Enum.map(history, & &1.version_action_type) == [:create, :update, :destroy]
      [key] = first |> Map.keys() |> Enum.map(&to_string/1)
      assert Enum.map(history, & &1.changes[key]) |> Enum.take(2) == ["A", "B"]
      # RED: no actor writes, changes or removes a row of it; CONTROL: the three rows above, written by the versioning
      [first_row | _] = history
      row_attrs = %{version_action_type: :update, version_source_id: row.id, org_id: a, changes: %{}}
      assert {:error, %Ash.Error.Forbidden{}} = create(version, row_attrs, actor(a, :owner))
      assert {:error, %Ash.Error.Forbidden{}} = upd(first_row, %{}, actor(a, :owner))
      # RED: another organization sees none of it; CONTROL: the three rows above
      assert version |> Ash.read!(actor: actor(org(), :admin)) == []
    end
  end

  test "Doc and Note: the text refuses a value that is an address or a number and takes prose" do
    a = org()

    for {resource, base} <- [{Doc, %{org_id: a, title: "Plan"}}, {Note, %{org_id: a}}] do
      assert described(resource, "body") =~ "a text that holds an email address or an international phone number, or is nothing but a US phone number or a US social security number, is refused"
      assert {:error, _} = create(resource, Map.put(base, :body, "zelda@example.test"), actor(a, :member))
      assert {:error, _} = create(resource, Map.put(base, :body, "800-555-1234"), actor(a, :member))
      assert {:ok, _} = create(resource, Map.put(base, :body, "The offices move in May."), actor(a, :member))
    end
  end

  test "Task and Project: what archiving takes along, what a change of state leaves alone, and no task below itself" do
    assert resource_text(Project) =~ "its tasks stay when it is archived"
    assert resource_text(Task) =~ "Archiving it archives its subtasks too"
    assert related(Task, "subtasks") =~ "archived and restored with it"
    assert related(Task, "parent") =~ "A write that would put a task below itself is refused, as is a parent of another organization"
    assert related(Task, "project") =~ "a write is refused unless it is in the same organization"
    assert described(Task, "status") =~ "pending by default. A change to completed fills completed_at"

    a = org()
    b = org()
    who = actor(a, :member)
    project = mk!(Project, a, %{name: "Move"})
    assert project.status == :active
    top = mk!(Task, a, %{title: "Pack", project_id: project.id})
    assert %{status: :pending, kind: :task, priority: :normal} = top
    below = mk!(Task, a, %{title: "Books", parent_id: top.id})

    assert {:error, _} = upd(top, %{parent_id: below.id}, who)
    assert {:error, _} = upd(top, %{parent_id: mk!(Task, b, %{title: "x"}).id}, who)
    assert {:error, _} = upd(top, %{project_id: mk!(Project, b, %{name: "x"}).id}, who)
    assert {:ok, %{status: :completed, completed_at: %DateTime{}} = done} = upd(below, %{status: :completed}, who)
    assert described(Task, "completed_at") =~ "emptied when the task is open again"
    assert {:ok, %{completed_at: nil}} = upd(done, %{status: :pending}, who)

    {:ok, _} = Archival.archive(project, actor: who)
    assert Enum.sort(ids(Task, who)) == Enum.sort([top.id, below.id])
    :ok = Ash.destroy(top, actor: who)
    assert ids(Task, who) == []
    {:ok, _} = Task |> Ash.Query.for_read(:archived) |> Ash.Query.filter(id == ^top.id) |> Ash.read_one!(actor: who) |> Archival.restore(actor: who)
    assert Enum.sort(ids(Task, who)) == Enum.sort([top.id, below.id])
  end

  test "a row of another organization is refused as page or article" do
    a = org()
    b = org()

    for {resource, rel, base, target} <- [{Block, "page", %{name: "Hero"}, Page}, {SeoMeta, "page", %{}, Page}, {SeoMeta, "post", %{}, Post}] do
      assert related(resource, rel) =~ "a write is refused unless it is in the same organization"
      key = String.to_existing_atom(rel <> "_id")
      attrs = Map.put(base, :org_id, a)
      assert {:error, %Ash.Error.Invalid{}} = create(resource, Map.put(attrs, key, mk!(target, b, %{title: "x"}).id), actor(a, :admin))
      assert {:ok, _} = create(resource, Map.put(attrs, key, mk!(target, a, %{title: "x"}).id), actor(a, :admin))
    end
  end

  test "Vault fields: a plain read is masked, and the actor's plane decides what resolving gives" do
    org_id = org()
    doc = mk!(Doc, org_id, %{title: "Plan", secure_body: "Zelda leaves in May"})
    note = mk!(Note, org_id, %{secure_body: "Zelda leaves in June"})

    for {row, field, plain} <- [
          {doc, :secure_body, "Zelda leaves in May"},
          {note, :secure_body, "Zelda leaves in June"}
        ] do
      resource = row.__struct__
      text = described(resource, to_string(field))
      assert text =~ "vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution"
      assert text =~ "AI egress masks it"

      base = %{id: Ash.UUID.generate(), org_id: org_id, role: :admin, kind: :tenant}
      load = fn actor -> resource |> Ash.Query.filter(id == ^row.id) |> Ash.Query.ensure_selected([field]) |> Ash.read_one!(actor: actor) end
      resolve = fn actor -> [load.(actor)] |> Samen.Api.PiiResolution.resolve(resource, actor, repo: Demo.Repo) |> hd() |> Map.fetch!(field) end

      raw = Map.fetch!(load.(Map.put(base, :plane, :tenant)), field)
      assert %Samen.Masked{} = raw
      refute inspect(raw) =~ plain

      # CONTROL: the tenant plane gets clear text; RED: an operator without a grant gets nothing, an impersonating one the mask
      assert inspect(resolve.(Map.put(base, :plane, :tenant))) =~ plain
      assert %Ash.ForbiddenField{} = resolve.(Map.put(base, :plane, :operator))
      assert %Samen.Masked{} = resolve.(Map.merge(base, %{plane: :operator, impersonation: %{session_id: "s"}}))
    end
  end
end
