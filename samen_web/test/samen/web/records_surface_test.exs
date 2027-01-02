defmodule Samen.Web.RecordsSurfaceTest do
  @moduledoc """
  ADR-056 D1-D3 - the generic record screen, driven through the REAL router (`Samen.WebTest.SecurityRouter`, built by
  `samen_records_routes/3` over `Samen.WebTest.Records.Item`, the shape of a generated `Vertical.Record`: an organisation
  policy on every action and no role rule, archivable, one vault field) with a REAL spine login. Tier one: tenant isolation on read and write, the PII write through the governed action, the secret
  clear for the tenant and never a `vt_*` token in the DOM, CSRF on the POST, authorization by role.

  Every refusal is paired with the positive control that proves the same request is served.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest
  import Samen.VaultTokenAssert

  alias Samen.WebTest.Records.Item
  alias Samen.WebTest.Records.Loose
  alias Samen.WebTest.Repo
  alias Samen.WebTest.SecurityHost
  alias Samen.WebTest.SpineAccounts, as: Accounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @secret "RECORDS-SECRET-9f3a"

  setup do
    prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    prev_delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      SecurityHost.revoke_all!()

      case prev do
        nil -> Application.delete_env(SecurityHost.otp_app(), :auth_required?)
        v -> Application.put_env(SecurityHost.otp_app(), :auth_required?, v)
      end

      case prev_delivery do
        nil -> Application.delete_env(:samen_core, :delivery_env)
        v -> Application.put_env(:samen_core, :delivery_env, v)
      end
    end)

    owner = Accounts.register!()
    member = Accounts.accept_into!(owner, :member)
    viewer = Accounts.accept_into!(owner, :viewer)
    stranger = Accounts.register!()
    %{owner: owner, member: member, viewer: viewer, stranger: stranger, org_id: owner.org.id}
  end

  # -- harness -----------------------------------------------------------------------------------------------------

  defp log_in(account) do
    conn = post(build_conn(), "/login", %{"login" => %{"email" => account.email, "password" => Accounts.password()}})
    assert redirected_to(conn)
    enforce_csrf(recycle(conn))
  end

  # `Phoenix.ConnTest` skips CSRF protection by default; the tests of this surface run with it ON, like a browser.
  defp enforce_csrf(conn), do: Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)

  # The create form's CSRF token, read off the served page like a browser would.
  defp csrf_token(html) do
    # the record form's own token (the page has others, e.g. the sign-out form's)
    [form] = Regex.run(~r/<form[^>]*id="record-form".*?<\/form>/s, html)
    [_, token] = Regex.run(~r/name="_csrf_token" value="([^"]*)"/, form)
    token
  end

  defp page(conn, org_id), do: get(conn, "/records?org=#{org_id}")

  defp post_record(conn, org_id, record, extra \\ %{}) do
    served = page(conn, org_id)
    token = csrf_token(html_response(served, 200))
    post(enforce_csrf(recycle(served)), form_action(served), Map.merge(%{"_csrf_token" => token, "record" => record}, extra))
  end

  # The create form's own action, as the browser would post it.
  defp form_action(conn), do: Regex.run(~r/id="record-form" method="post" action="([^"]+)"/, html_response(conn, 200)) |> List.last() |> String.replace("&amp;", "&")

  defp notes(org_id, resource \\ Item) do
    require Ash.Query

    resource
    |> Ash.Query.filter(org_id == ^org_id)
    |> Ash.Query.ensure_selected([:name, :secret])
    |> Ash.read!(authorize?: false)
  end

  defp seed_note!(org_id, attrs, resource \\ Item) do
    scope = Samen.Web.TenantActor.system_scope(mount(resource), org_id)

    resource
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org_id), scope: scope)
    |> Ash.create!()
  end

  defp mount(resource \\ Item) do
    Samen.Web.Mount.new(:records, Samen.WebTest.Records, Repo, labels: %{records_resource: resource})
  end

  # -- the screen --------------------------------------------------------------------------------------------------

  test "the owner's screen lists their own organisation's records and shows a create form" do
    %{owner: owner, org_id: org_id, stranger: stranger} = ctx = context()
    seed_note!(org_id, %{name: "own-note-body", secret: @secret})
    seed_note!(stranger.org.id, %{name: "foreign-note-body", secret: "FOREIGN-SECRET"})

    html = owner |> log_in() |> page(org_id) |> html_response(200)

    assert html =~ "own-note-body"
    assert html =~ @secret
    refute html =~ "foreign-note-body"
    refute html =~ "FOREIGN-SECRET"
    assert html =~ ~s(method="post")
    assert html =~ ~s(name="record[secret]")
    refute html =~ ~s(name="record[org_id]")
    _ = ctx
  end

  test "anonymous GET is sent to the login page; a POST without a CSRF token is refused and writes nothing" do
    assert redirected_to(get(build_conn(), "/records")) =~ "/login"

    conn = build_conn() |> Plug.Test.init_test_session(%{}) |> enforce_csrf()
    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn -> post(conn, "/records", %{"record" => %{"name" => "x"}}) end
    assert notes(context().org_id) == []
  end

  # -- write: tenant isolation, PII through the governed action ----------------------------------------------------

  test "a member's POST creates the record in their own organisation; a posted org id is ignored" do
    %{member: member, org_id: org_id, stranger: stranger} = context()
    conn = log_in(member)

    resp = post_record(conn, org_id, %{"name" => "posted-body", "secret" => @secret}, %{"org_id" => stranger.org.id})
    assert redirected_to(resp) =~ "/records"

    assert [%{name: "posted-body"}] = notes(org_id)
    assert notes(stranger.org.id) == []

    # a posted org id inside the record map is not a form field either
    second = post_record(conn, org_id, %{"name" => "second", "org_id" => stranger.org.id})
    assert redirected_to(second) =~ "status=saved"
    assert notes(stranger.org.id) == []
    assert length(notes(org_id)) == 2
  end

  test "the secret is a vault token at rest, clear for the tenant, and no vault token reaches the DOM" do
    %{owner: owner, org_id: org_id} = context()
    conn = log_in(owner)
    post_record(conn, org_id, %{"name" => "vaulted", "secret" => @secret})

    [%{id: id}] = notes(org_id)

    %{rows: [[raw]]} =
      Repo.query!("SELECT pii_wrr_secret FROM wrr_item WHERE wrr_id = $1", [Ecto.UUID.dump!(id)])

    assert String.starts_with?(raw, "vt_")
    refute raw == @secret

    html = conn |> page(org_id) |> html_response(200)
    assert html =~ @secret
    refute_vault_token(html)
  end

  test "a viewer's POST is refused and writes nothing; a member's identical POST is served", %{viewer: viewer, member: member, org_id: org_id} do
    viewer_conn = log_in(viewer)
    refute viewer_conn |> page(org_id) |> html_response(200) =~ "record-form"
    # a crafted POST (CSRF is proven in its own test; the viewer's page carries no form to read a token from)
    assert viewer_conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("/records?org=#{org_id}", %{"record" => %{"name" => "viewer-body"}}) |> response(403)
    assert notes(org_id) == []

    assert post_record(log_in(member), org_id, %{"name" => "member-body"}) |> redirected_to()
    assert [%{name: "member-body"}] = notes(org_id)
  end

  test "a POST without the CSRF token is refused; with it the same POST is served", %{owner: owner, org_id: org_id} do
    conn = log_in(owner)
    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      post(conn, "/records?org=#{org_id}", %{"record" => %{"name" => "no-token"}})
    end

    assert notes(org_id) == []

    post_record(conn, org_id, %{"name" => "with-token"})
    assert [%{name: "with-token"}] = notes(org_id)
  end

  test "a stranger signed in elsewhere sees and writes only their own organisation", %{stranger: stranger, org_id: org_id} do
    seed_note!(org_id, %{name: "owners-note"})
    conn = log_in(stranger)
    # asking for the owner's organisation selects among the stranger's own: the gate pins it
    html = conn |> page(org_id) |> html_response(200)
    refute html =~ "owners-note"

    post_record(conn, org_id, %{"name" => "strangers-note"})
    assert Enum.map(notes(org_id), & &1.name) == ["owners-note"]
    assert [%{name: "strangers-note"}] = notes(stranger.org.id)
  end

  # -- archive / restore ---------------------------------------------------------------------------------------------

  test "archive hides a record and restore brings it back (the resource's own substrate)" do
    %{org_id: org_id} = context()
    note = seed_note!(org_id, %{name: "archive-me"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    assert :ok = Samen.Web.Records.set_archived(mount(), scope, :archive, note.id)
    assert notes(org_id) == []
    assert :ok = Samen.Web.Records.set_archived(mount(), scope, :restore, note.id)
    assert [%{name: "archive-me"}] = notes(org_id)
  end

  test "archive refuses another organisation's record id" do
    %{org_id: org_id, stranger: stranger} = context()
    foreign = seed_note!(stranger.org.id, %{name: "foreign"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    assert {:error, :not_found} = Samen.Web.Records.set_archived(mount(), scope, :archive, foreign.id)
    assert [%{name: "foreign"}] = notes(stranger.org.id)
  end

  test "one record is found by its own id, archived or not; another organisation's, an unknown and a malformed id are not found" do
    %{org_id: org_id, stranger: stranger} = context()
    [first, second] = for name <- ["first", "second"], do: seed_note!(org_id, %{name: name})
    foreign = seed_note!(stranger.org.id, %{name: "foreign"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    for note <- [first, second] do
      assert {:ok, %{id: id}} = Samen.Web.Records.find(mount(), scope, note.id)
      assert id == note.id
    end

    assert :ok = Samen.Web.Records.set_archived(mount(), scope, :archive, first.id)
    assert {:ok, %{id: archived}} = Samen.Web.Records.find(mount(), scope, first.id)
    assert archived == first.id

    for id <- [foreign.id, Ash.UUID.generate(), "not-an-id"] do
      assert {:error, :not_found} = Samen.Web.Records.find(mount(), scope, id)
    end
  end


  # -- the connected screen (the same governed create, through the LiveView events, as an open page) ---------------

  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.Web.Records.IndexLive

  defp open(account, org_id), do: H.open_socket(H.log_in(account), IndexLive, "/records", org_id)
  defp rows(socket), do: Enum.map(socket.assigns.page.items, & &1.name)

  test "the create event saves in the organisation the gate pinned; a viewer's crafted event is refused", ctx do
    %{member: member, viewer: viewer, org_id: org_id, stranger: stranger} = ctx

    socket = open(member, org_id)
    assert socket.assigns.can_write

    socket =
      H.live_event(IndexLive, "create", %{"record" => %{"name" => "live-body", "secret" => @secret, "org_id" => stranger.org.id}}, socket)

    assert socket.assigns.notice == "Record saved."
    assert rows(socket) == ["live-body"]
    assert [%{name: "live-body"}] = notes(org_id)
    assert notes(stranger.org.id) == []

    vsocket = open(viewer, org_id)
    refute vsocket.assigns.can_write
    vsocket = H.live_event(IndexLive, "create", %{"record" => %{"name" => "viewer-live"}}, vsocket)
    assert vsocket.assigns.form_errors == ["You don't have permission to change records."]
    assert length(notes(org_id)) == 1
  end

  test "archive and restore events move a record out of and back into the list", %{owner: owner, org_id: org_id} do
    note = seed_note!(org_id, %{name: "toggle-me"})
    socket = open(owner, org_id)
    assert rows(socket) == ["toggle-me"]

    socket = H.live_event(IndexLive, "archive_record", %{"id" => note.id}, socket)
    assert rows(socket) == []
    assert notes(org_id) == []

    socket = H.live_event(IndexLive, "toggle_archived", %{}, socket)
    assert rows(socket) == ["toggle-me"]

    socket = H.live_event(IndexLive, "restore_record", %{"id" => note.id}, socket)
    assert rows(socket) == []
    assert [%{name: "toggle-me"}] = notes(org_id)
  end

  # -- the mount names the resource, a request never does ----------------------------------------------------------

  test "a mount naming a resource outside its domain serves nothing; one inside it serves the resource" do
    # a resource that meets every other rule, mounted over a domain it does not belong to
    outside = Samen.Web.Mount.new(:records, Samen.Scopes.Docs, Repo, labels: %{records_resource: Item})
    unnamed = Samen.Web.Mount.new(:records, Samen.Scopes.Docs, Repo)

    assert {:error, :unknown_resource} = Samen.Web.Records.resource(outside)
    assert {:error, :unknown_resource} = Samen.Web.Records.resource(unnamed)
    assert {:ok, Item} = Samen.Web.Records.resource(mount())
  end

  test "the columns and form fields come from the resource: PII included, org_id and id never", _ctx do
    columns = Enum.map(Samen.Web.Records.columns(Item), & &1.name)
    fields = Enum.map(Samen.Web.Records.form_fields(Item), & &1.name)

    assert :secret in columns and :name in columns
    assert :secret in fields and :name in fields
    refute Enum.any?([:org_id, :id, :inserted_at, :archived_at], &(&1 in columns or &1 in fields))
    assert Enum.find(Samen.Web.Records.columns(Item), &(&1.name == :secret)).pii?
  end

  defmodule KeptBack do
    @moduledoc false
    use Ash.Resource, domain: nil, validate_domain_inclusion?: false

    attributes do
      uuid_primary_key :id
      attribute :title, :string, public?: true
      attribute :internal_note, :string, public?: false
    end
  end

  test "an attribute the resource does not make public is no column" do
    assert Enum.map(Samen.Web.Records.columns(KeptBack), & &1.name) == [:title]
  end

  # -- the operator's own fields (`Samen.OperatorFields`): `x_limit` is the operator's, the other two are the organisation's ----------

  test "every operator's field is a column under its declared label; only the ones people write are on the form", %{owner: owner, org_id: org_id} do
    fields = for %{operator: %{}} = column <- Samen.Web.Records.columns(Item), do: {column.name, column.label, column.pii?}
    assert fields == [{:x_limit, "Credit limit", false}, {:x_tax_id, "Tax number", true}, {:x_remark, "Remark", false}]
    assert Enum.map(Samen.Web.Records.form_fields(Item), & &1.name) == [:name, :secret]

    html = owner |> log_in() |> page(org_id) |> html_response(200)
    assert html =~ ~s(name="record[x_tax_id]")
    assert html =~ ~s(name="record[x_remark]")
    refute html =~ ~s(name="record[x_limit]")
  end

  test "a member posts the fields people write; the operator's field is no part of what the form saves, for the owner too", ctx do
    %{owner: owner, member: member, org_id: org_id} = ctx
    conn = log_in(member)
    resp = post_record(conn, org_id, %{"name" => "with-fields", "x_tax_id" => @secret, "x_remark" => "in May"})
    assert redirected_to(resp) =~ "status=saved"

    html = conn |> page(org_id) |> html_response(200)
    assert html =~ "in May"
    assert html =~ @secret
    refute_vault_token(html)

    post_record(log_in(owner), org_id, %{"name" => "crafted", "x_limit" => "EUR 900000"})
    assert %{x_limit: nil} = Item |> Ash.read!(authorize?: false) |> Enum.find(&(&1.name == "crafted"))
  end

  test "a value the operator wrote is shown to the organisation in the form of its type", %{viewer: viewer, org_id: org_id} do
    seed = %{name: "limited", x_limit: "EUR 5000", org_id: org_id}
    Item |> Ash.Changeset.for_create(:create, seed) |> Ash.create!(authorize?: false)
    assert viewer |> log_in() |> page(org_id) |> html_response(200) =~ ~r/<td[^>]*record-x_limit[^>]*>\s*EUR 5000\s*</
  end

  test "a required field is asked for by its label, and a value that is not one of the choices is named" do
    %{org_id: org_id} = context()
    scope = Samen.Web.TenantActor.system_scope(mount(Loose), org_id)
    create = &Samen.Web.Records.create(mount(Loose), org_id, scope, &1)

    assert {:error, {:invalid, ["Sales region is required"]}} = create.(%{"name" => "one"})
    assert {:error, {:invalid, ["Sales region is required"]}} = create.(%{"name" => "one", "x_region" => " "})
    assert {:error, {:invalid, ["Sales region is not valid"]}} = create.(%{"name" => "one", "x_region" => "west"})
    assert notes(org_id, Loose) == []
    assert {:ok, _} = create.(%{"name" => "one", "x_region" => "north"})
    assert [%{name: "one"}] = notes(org_id, Loose)
  end

  test "an anonymous POST is sent to the login page and writes nothing; the signed-in POST is served", %{owner: owner, org_id: org_id} do
    anon = Plug.Conn.put_private(build_conn(), :plug_skip_csrf_protection, true)
    assert anon |> post("/records", %{"record" => %{"name" => "anon"}}) |> redirected_to() =~ "/login"
    assert notes(org_id) == []

    post_record(log_in(owner), org_id, %{"name" => "signed-in"})
    assert [%{name: "signed-in"}] = notes(org_id)
  end

  test "cells show every plain value the way a person reads it" do
    cell = &Samen.Web.Records.cell/1
    assert cell.(true) == "true"
    assert cell.(false) == "false"
    assert cell.(42) == "42"
    assert cell.(1.5) == "1.5"
    assert cell.(:open) == "open"
    assert cell.(Decimal.new("2.50")) == "2.50"
    assert cell.(~D[2026-12-21]) == "2026-12-21"
    assert cell.(%{a: 1}) == "(structured value)"
  end

  test "create takes an organisation id; a value that is not a map is an invalid-input answer", %{org_id: org_id} do
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)
    none = Process.get(:no_such_key)
    assert_raise FunctionClauseError, fn -> Samen.Web.Records.create(mount(), none, scope, %{}) end
    assert {:error, {:invalid, ["The form is not valid"]}} = Samen.Web.Records.create(mount(), org_id, scope, none)
    assert {:ok, _} = Samen.Web.Records.create(mount(), org_id, scope, %{"name" => "ok"})
  end

  test "a refused value comes back as a value-free message naming the field", %{org_id: org_id} do
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)
    assert {:error, {:invalid, [message]}} = Samen.Web.Records.create(mount(), org_id, scope, %{"name" => "jane.doe@example.com"})
    assert message == "Name is not valid"
    refute message =~ "jane"
    assert notes(org_id) == []
  end

  test "the filter box searches the plain text columns and never the vaulted one", %{org_id: org_id} do
    seed_note!(org_id, %{name: "needle-in-body", secret: "plain-secret-1"})
    seed_note!(org_id, %{name: "other", secret: "needle-in-secret"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    page = Samen.Web.Records.page(mount(), scope, %Samen.Web.ListState{filter: "needle", sort: {:inserted_at, :desc}})
    assert Enum.map(page.items, & &1.name) == ["needle-in-body"]
    assert page.error == nil
  end

  test "a page says how many records the organisation has in all", %{org_id: org_id} do
    for i <- 1..3, do: seed_note!(org_id, %{name: "note #{i}", secret: "s"})
    page = Samen.Web.Records.page(mount(), Samen.Web.TenantActor.system_scope(mount(), org_id), %Samen.Web.ListState{page_size: 2, sort: {:inserted_at, :desc}})
    assert {length(page.items), page.total_estimate} == {2, 3}
  end

  # -- the screen holds the organisation boundary itself ------------------------------------------------------------

  defp skip_csrf(conn), do: Plug.Conn.put_private(conn, :plug_skip_csrf_protection, true)

  defp refused_mount_page(owner, org_id, path) do
    html = owner |> log_in() |> get("#{path}?org=#{org_id}") |> html_response(200)
    assert html =~ "Records unavailable"
    refute html =~ ~s(id="record-form")
    html
  end

  test "a resource of the mounted domain with no organisation policy serves nothing, and a POST to it creates nothing; the organisation-scoped fixture on the same router serves",
       %{owner: owner, org_id: org_id} do
    scope = Samen.Web.TenantActor.system_scope(mount(Samen.WebTest.RichTypes.Item), org_id)

    Samen.WebTest.RichTypes.Item
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, name: "no-policy-row"}, scope: scope)
    |> Ash.create!()

    seed_note!(org_id, %{name: "scoped-row"})

    html = refused_mount_page(owner, org_id, "/no-policy-records")
    refute html =~ "no-policy-row"

    conn = log_in(owner)
    assert conn |> skip_csrf() |> post("/no-policy-records?org=#{org_id}", %{"record" => %{"name" => "crafted"}}) |> response(404)
    assert Samen.WebTest.RichTypes.Item |> Ash.read!(authorize?: false) |> Enum.map(& &1.name) == ["no-policy-row"]

    # the same for a resource that has an authorizer, the org_id column and the keyset sort, with a policy that never names the organisation
    seed_note!(org_id, %{name: "open-row"}, Samen.WebTest.Records.Open)
    html = refused_mount_page(owner, org_id, "/open-records")
    refute html =~ "open-row"
    assert conn |> skip_csrf() |> post("/open-records?org=#{org_id}", %{"record" => %{"name" => "crafted"}}) |> response(404)
    assert Samen.WebTest.Records.Open |> Ash.read!(authorize?: false) |> Enum.map(& &1.name) == ["open-row"]

    assert conn |> page(org_id) |> html_response(200) =~ "scoped-row"
  end

  test "a framework-internal resource of the mounted domain serves nothing; the fixture serves", %{owner: owner, org_id: org_id} do
    refused_mount_page(owner, org_id, "/internal-records")
    assert owner |> log_in() |> skip_csrf() |> post("/internal-records?org=#{org_id}", %{"record" => %{"name" => "x"}}) |> response(404)
    assert {:ok, Item} = Samen.Web.Records.resource(mount())
  end

  test "an organisation-scoped resource without the inserted_at keyset sort serves nothing; the fixture serves", %{owner: owner, org_id: org_id} do
    refused_mount_page(owner, org_id, "/unsorted-records")
    assert owner |> log_in() |> skip_csrf() |> post("/unsorted-records?org=#{org_id}", %{"record" => %{"body" => "x"}}) |> response(404)
    assert {:error, :unknown_resource} = Samen.Web.Records.resource(Samen.Web.Mount.new(:records, Samen.Scopes.Docs, Repo, labels: %{records_resource: Samen.Scopes.Docs.Note}))
    assert {:ok, Item} = Samen.Web.Records.resource(mount())
  end

  test "a resource whose policy lets reads through shows only the acting organisation's rows" do
    %{org_id: org_id, stranger: stranger} = context()
    seed_note!(org_id, %{name: "own-loose"}, Loose)
    seed_note!(stranger.org.id, %{name: "other-loose"}, Loose)
    scope = Samen.Web.TenantActor.system_scope(mount(Loose), org_id)

    page = Samen.Web.Records.page(mount(Loose), scope, %Samen.Web.ListState{sort: {:inserted_at, :desc}})
    assert Enum.map(page.items, & &1.name) == ["own-loose"]
  end

  test "the page resolves the vault field on the acting plane for a resource that carries no resolution preparation" do
    %{org_id: org_id} = context()
    seed_note!(org_id, %{name: "needs-resolution", secret: @secret}, Loose)
    scope = Samen.Web.TenantActor.system_scope(mount(Loose), org_id)

    page = Samen.Web.Records.page(mount(Loose), scope, %Samen.Web.ListState{sort: {:inserted_at, :desc}})
    assert [%{secret: @secret}] = page.items

    op = %{mount(Loose) | plane: Samen.Web.Plane.operator("op-1", org_id, nil)}
    [masked] = Samen.Web.Records.page(op, Samen.Web.Plane.scope(op.plane, org_id), %Samen.Web.ListState{sort: {:inserted_at, :desc}}).items
    assert_plane_masked!(masked.secret, @secret)
  end

  test "on that resource the id of another organisation's row is not found for archive and for restore; the row is unchanged" do
    %{org_id: org_id, stranger: stranger} = context()
    other = seed_note!(stranger.org.id, %{name: "other-loose"}, Loose)
    scope = Samen.Web.TenantActor.system_scope(mount(Loose), org_id)

    assert {:error, :not_found} = Samen.Web.Records.set_archived(mount(Loose), scope, :archive, other.id)
    assert [%{name: "other-loose"}] = notes(stranger.org.id, Loose)

    {:ok, _} = Samen.Archival.archive(other, authorize?: false)
    assert notes(stranger.org.id, Loose) == []
    assert {:error, :not_found} = Samen.Web.Records.set_archived(mount(Loose), scope, :restore, other.id)
    assert notes(stranger.org.id, Loose) == []

    # control: the same calls for the row of the acting organisation
    own = seed_note!(org_id, %{name: "own-loose"}, Loose)
    assert :ok = Samen.Web.Records.set_archived(mount(Loose), scope, :archive, own.id)
    assert notes(org_id, Loose) == []
    assert :ok = Samen.Web.Records.set_archived(mount(Loose), scope, :restore, own.id)
    assert [%{name: "own-loose"}] = notes(org_id, Loose)
  end

  test "a person who belongs to two organisations, acting in one, sees and changes only that organisation's rows", ctx do
    %{owner: owner, org_id: org_id, stranger: stranger} = ctx
    Accounts.also_accept_into!(stranger, owner, :member)
    own = seed_note!(org_id, %{name: "mine"}, Loose)
    other = seed_note!(stranger.org.id, %{name: "theirs"}, Loose)

    socket = H.open_socket(H.log_in(owner), IndexLive, "/loose-records", org_id)
    assert rows(socket) == ["mine"]

    # a create that names the other organisation lands in the acting one
    socket = H.live_event(IndexLive, "create", %{"record" => %{"name" => "made-in-a", "x_region" => "north", "org_id" => stranger.org.id}}, socket)
    assert Enum.sort(Enum.map(notes(org_id, Loose), & &1.name)) == ["made-in-a", "mine"]
    assert Enum.map(notes(stranger.org.id, Loose), & &1.name) == ["theirs"]
    made = Enum.find(notes(org_id, Loose), &(&1.name == "made-in-a"))
    socket = H.live_event(IndexLive, "archive_record", %{"id" => made.id}, socket)
    assert rows(socket) == ["mine"]

    socket = H.live_event(IndexLive, "archive_record", %{"id" => other.id}, socket)
    assert [%{name: "theirs"}] = notes(stranger.org.id, Loose)
    assert rows(socket) == ["mine"]

    socket = H.live_event(IndexLive, "archive_record", %{"id" => own.id}, socket)
    assert rows(socket) == []
    socket = H.live_event(IndexLive, "toggle_archived", %{}, socket)
    assert Enum.sort(rows(socket)) == ["made-in-a", "mine"]
    {:ok, _} = Samen.Archival.archive(other, authorize?: false)
    socket = H.live_event(IndexLive, "restore_record", %{"id" => other.id}, socket)
    assert notes(stranger.org.id, Loose) == []
    assert Enum.sort(rows(socket)) == ["made-in-a", "mine"]
  end

  # -- viewer events: the page's role gate is the refusal ---------------------------------------------------------

  test "a viewer's create, archive and restore events change no row; a member's identical events change them", ctx do
    %{member: member, viewer: viewer, org_id: org_id} = ctx
    live = seed_note!(org_id, %{name: "live-row"})
    gone = seed_note!(org_id, %{name: "archived-row"})
    {:ok, _} = Samen.Archival.archive(gone, authorize?: false)

    vsocket = open(viewer, org_id)
    refute vsocket.assigns.can_write
    vsocket = H.live_event(IndexLive, "create", %{"record" => %{"name" => "viewer-made"}}, vsocket)
    assert Enum.map(notes(org_id), & &1.name) == ["live-row"], "the viewer's create wrote a row"
    assert vsocket.assigns.form_errors != []
    vsocket = H.live_event(IndexLive, "archive_record", %{"id" => live.id}, vsocket)
    assert Enum.map(notes(org_id), & &1.name) == ["live-row"], "the viewer's archive hid the live row"
    assert vsocket.assigns.form_errors != []
    vsocket = H.live_event(IndexLive, "toggle_archived", %{}, vsocket)
    vsocket = H.live_event(IndexLive, "restore_record", %{"id" => gone.id}, vsocket)
    assert Enum.map(notes(org_id), & &1.name) == ["live-row"], "the viewer's restore brought the archived row back"
    assert vsocket.assigns.form_errors != []

    msocket = open(member, org_id)
    msocket = H.live_event(IndexLive, "create", %{"record" => %{"name" => "member-made"}}, msocket)
    msocket = H.live_event(IndexLive, "archive_record", %{"id" => live.id}, msocket)
    msocket = H.live_event(IndexLive, "toggle_archived", %{}, msocket)
    _ = H.live_event(IndexLive, "restore_record", %{"id" => gone.id}, msocket)
    assert notes(org_id) |> Enum.map(& &1.name) |> Enum.sort() == ["archived-row", "member-made"]
  end

  # -- a request body that is not a map ---------------------------------------------------------------------------

  test "a record value that is not a map is an invalid-input answer, on the event and on the POST", %{owner: owner, org_id: org_id} do
    socket = H.live_event(IndexLive, "create", %{"record" => "x"}, open(owner, org_id))
    assert socket.assigns.form_errors == ["The form is not valid"]

    served = owner |> log_in() |> page(org_id)
    token = csrf_token(html_response(served, 200))
    resp = post(enforce_csrf(recycle(served)), form_action(served), %{"_csrf_token" => token, "record" => "x"})
    assert redirected_to(resp) =~ "status=invalid"
    assert notes(org_id) == []
  end

  # -- the operator plane reads the same page masked ---------------------------------------------------------------

  test "on the operator plane the page resolves the vault field masked: no plaintext, no vault token", %{org_id: org_id} do
    seed_note!(org_id, %{name: "op-row", secret: @secret})
    plane = Samen.Web.Plane.operator("op-1", org_id, nil)
    op_mount = %{mount() | plane: plane}
    scope = Samen.Web.Plane.scope(plane, org_id)

    page = Samen.Web.Records.page(op_mount, scope, %Samen.Web.ListState{sort: {:inserted_at, :desc}})
    assert [item] = page.items
    assert item.name == "op-row"
    assert_plane_masked!(item.secret, @secret)

    cells = Enum.map_join(Samen.Web.Records.columns(Item), " ", &Samen.Web.Records.cell(Map.get(item, &1.name)))
    assert_masked_dom!(cells, [@secret])

    # control: the same row on the tenant plane is clear
    tenant = Samen.Web.Records.page(mount(), Samen.Web.TenantActor.system_scope(mount(), org_id), %Samen.Web.ListState{sort: {:inserted_at, :desc}})
    assert [%{secret: @secret}] = tenant.items
  end

  # -- the macro mounts the tenant plane only ---------------------------------------------------------------------

  defp records_router_source(module, extra) do
    """
    defmodule #{module} do
      use Phoenix.Router
      import Phoenix.LiveView.Router
      import Samen.Web.Router

      scope "/" do
        samen_records_routes(:records, Samen.WebTest.Records, resource: Samen.WebTest.Records.Item, repo: Samen.WebTest.Repo, #{extra})
      end
    end
    """
  end

  test "mounting the screen on a plane other than the tenant plane is refused when the router compiles; the tenant mount compiles" do
    assert_raise ArgumentError, ~r/tenant plane/, fn ->
      Code.compile_string(records_router_source("Samen.WebTest.RecordsOperatorRouter", "plane: :operator"))
    end

    assert_raise ArgumentError, ~r/tenant plane/, fn ->
      Code.compile_string(records_router_source("Samen.WebTest.RecordsOtherPlaneRouter", "plane: :aggregate"))
    end

    compiled = Code.compile_string(records_router_source("Samen.WebTest.RecordsTenantRouter", "plane: :tenant"))
    module = Samen.WebTest.RecordsTenantRouter
    assert Enum.any?(compiled, fn {m, _} -> m == module end)
    assert Enum.any?(Phoenix.Router.routes(module), &(&1.path == "/records" and &1.verb == :post))
    for {m, _} <- compiled, do: (:code.purge(m); :code.delete(m))
  end

  # -- masking: the three proofs for this surface's tenant plane ---------------------------------------------------

  test "an operator with an open session for an organisation reads none of its rows at the tenant screen", %{stranger: operator, owner: owner, org_id: org_id} do
    seed_note!(org_id, %{name: "tenant-only-body", secret: @secret})
    _ = open_impersonation!(operator.credential.id, org_id)

    # the session is real: the operator's own drill-in gate admits it
    assert {:ok, %{plane: :operator}, _} = Samen.Web.Operator.Impersonation.gate(operator.credential.id, org_id)

    html = operator |> log_in() |> page(org_id) |> html_response(200)
    refute html =~ "tenant-only-body"
    refute html =~ @secret

    # and a mount that resolves the person in that very organisation refuses them: impersonation is not a membership
    mount = %{mount() | labels: %{otp_app: SecurityHost.otp_app(), authn: {:app_env, SecurityHost.otp_app(), :auth_required?}, identity_namespace: Samen.WebTest.Operator, records_resource: Item}}
    assert Samen.Web.TenantActor.scope(mount, org_id, {:credential, operator.credential.id}) == :denied
    assert {:ok, _} = Samen.Web.TenantActor.scope(mount, org_id, {:credential, owner.credential.id})
    assert owner |> log_in() |> page(org_id) |> html_response(200) =~ "tenant-only-body"
  end

  test "masking: tenant clear, operator-without-grant masked, and the mask assertion is refutable" do
    %{org_id: org_id} = context()
    note = seed_note!(org_id, %{secret: @secret})
    require Ash.Query

    read =
      Item |> Ash.Query.filter(id == ^note.id) |> Ash.Query.ensure_selected([:secret]) |> Ash.read_one!(authorize?: false)

    opts = [repo: Repo, grant: Samen.Web.RecordsSurfaceTest.DenyGrant]
    tenant = resolve_on_plane(read, Item, :tenant, opts)
    operator = resolve_on_plane(read, Item, :operator, opts)

    assert_plane_clear!(tenant.secret, @secret)
    assert_plane_masked!(operator.secret, @secret)
    assert_masked_dom!(Samen.Web.Records.cell(operator.secret), [@secret])
    assert_leak_detected!("<td>#{@secret}</td>", @secret)
  end

  test "the screen's cells: a masked value is the mask, never the token" do
    assert Samen.Web.Records.cell(%Samen.Masked{token: "vt_abc", label: :secret}) == "••••"
    assert Samen.Web.Records.cell(nil) == ""
    assert Samen.Web.Records.cell(["a", "b"]) == "a, b"
  end

  defmodule DenyGrant do
    @moduledoc false
    def granted?(_ctx), do: false
  end

  defp context do
    # the setup map, rebuilt for helpers that do not take it
    Process.get(:records_ctx)
  end

  setup %{owner: owner, org_id: org_id, stranger: stranger} = ctx do
    Process.put(:records_ctx, ctx)
    _ = {owner, org_id, stranger}
    :ok
  end
end
