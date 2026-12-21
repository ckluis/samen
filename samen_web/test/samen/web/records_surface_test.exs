defmodule Samen.Web.RecordsSurfaceTest do
  @moduledoc """
  ADR-056 D1-D3 - the generic record screen, driven through the REAL router (`Samen.WebTest.SecurityRouter`, built by
  `samen_records_routes/3` over the Docs `Note`: a scalar vault field `secure_body`, archivable, member-gated writes) with a
  REAL spine login. Tier one: tenant isolation on read and write, the PII write through the governed action, the secret
  clear for the tenant and never a `vt_*` token in the DOM, CSRF on the POST, authorization by role.

  Every refusal is paired with the positive control that proves the same request is served.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest
  import Samen.VaultTokenAssert

  alias Samen.WebTest.Docs.Note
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
    [_, token] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, form)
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

  defp notes(org_id) do
    require Ash.Query

    Note
    |> Ash.Query.filter(org_id == ^org_id)
    |> Ash.Query.ensure_selected([:body, :secure_body])
    |> Ash.read!(authorize?: false)
  end

  defp seed_note!(org_id, attrs) do
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    Note
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org_id), scope: scope)
    |> Ash.create!()
  end

  defp mount, do: Samen.Web.Mount.new(:records, Samen.WebTest.Docs, Repo, labels: %{records_resource: Note})

  # -- the screen --------------------------------------------------------------------------------------------------

  test "the owner's screen lists their own organisation's records and shows a create form" do
    %{owner: owner, org_id: org_id, stranger: stranger} = ctx = context()
    seed_note!(org_id, %{body: "own-note-body", secure_body: @secret})
    seed_note!(stranger.org.id, %{body: "foreign-note-body", secure_body: "FOREIGN-SECRET"})

    html = owner |> log_in() |> page(org_id) |> html_response(200)

    assert html =~ "own-note-body"
    assert html =~ @secret
    refute html =~ "foreign-note-body"
    refute html =~ "FOREIGN-SECRET"
    assert html =~ ~s(method="post")
    assert html =~ ~s(name="record[secure_body]")
    refute html =~ ~s(name="record[org_id]")
    _ = ctx
  end

  test "anonymous reaches the login page, on the screen and on the POST" do
    assert redirected_to(get(build_conn(), "/records")) =~ "/login"

    conn = build_conn() |> Plug.Test.init_test_session(%{}) |> enforce_csrf()
    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn -> post(conn, "/records", %{"record" => %{"body" => "x"}}) end
    assert notes(context().org_id) == []
  end

  # -- write: tenant isolation, PII through the governed action ----------------------------------------------------

  test "a member's POST creates the record in their own organisation; a posted org id is ignored" do
    %{member: member, org_id: org_id, stranger: stranger} = context()
    conn = log_in(member)

    resp = post_record(conn, org_id, %{"body" => "posted-body", "secure_body" => @secret}, %{"org_id" => stranger.org.id})
    assert redirected_to(resp) =~ "/records"

    assert [%{body: "posted-body"}] = notes(org_id)
    assert notes(stranger.org.id) == []

    # a posted org id inside the record map is not a form field either
    post_record(conn, org_id, %{"body" => "second", "org_id" => stranger.org.id})
    assert notes(stranger.org.id) == []
    assert length(notes(org_id)) == 2
  end

  test "the secret is a vault token at rest, clear for the tenant, and no vault token reaches the DOM" do
    %{owner: owner, org_id: org_id} = context()
    conn = log_in(owner)
    post_record(conn, org_id, %{"body" => "vaulted", "secure_body" => @secret})

    [%{id: id}] = notes(org_id)

    %{rows: [[raw]]} =
      Ecto.Adapters.SQL.query!(Repo, "SELECT pii_wdn_secure_body FROM wdn_note WHERE wdn_id = $1", [Ecto.UUID.dump!(id)])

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
    assert viewer_conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("/records?org=#{org_id}", %{"record" => %{"body" => "viewer-body"}}) |> response(403)
    assert notes(org_id) == []

    assert post_record(log_in(member), org_id, %{"body" => "member-body"}) |> redirected_to()
    assert [%{body: "member-body"}] = notes(org_id)
  end

  test "a POST without the CSRF token is refused; with it the same POST is served", %{owner: owner, org_id: org_id} do
    conn = log_in(owner)
    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      post(conn, "/records?org=#{org_id}", %{"record" => %{"body" => "no-token"}})
    end

    assert notes(org_id) == []

    post_record(conn, org_id, %{"body" => "with-token"})
    assert [%{body: "with-token"}] = notes(org_id)
  end

  test "a stranger signed in elsewhere sees and writes only their own organisation", %{stranger: stranger, org_id: org_id} do
    seed_note!(org_id, %{body: "owners-note"})
    conn = log_in(stranger)
    # asking for the owner's organisation selects among the stranger's own: the gate pins it
    html = conn |> page(org_id) |> html_response(200)
    refute html =~ "owners-note"

    post_record(conn, org_id, %{"body" => "strangers-note"})
    assert Enum.map(notes(org_id), & &1.body) == ["owners-note"]
    assert [%{body: "strangers-note"}] = notes(stranger.org.id)
  end

  # -- archive / restore ---------------------------------------------------------------------------------------------

  test "archive hides a record and restore brings it back (the resource's own substrate)" do
    %{org_id: org_id} = context()
    note = seed_note!(org_id, %{body: "archive-me"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    assert :ok = Samen.Web.Records.set_archived(mount(), scope, :archive, note.id)
    assert notes(org_id) == []
    assert :ok = Samen.Web.Records.set_archived(mount(), scope, :restore, note.id)
    assert [%{body: "archive-me"}] = notes(org_id)
  end

  test "archive refuses another organisation's record id" do
    %{org_id: org_id, stranger: stranger} = context()
    foreign = seed_note!(stranger.org.id, %{body: "foreign"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    assert {:error, :not_found} = Samen.Web.Records.set_archived(mount(), scope, :archive, foreign.id)
    assert [%{body: "foreign"}] = notes(stranger.org.id)
  end


  # -- the connected screen (the same governed create, through the LiveView events, as an open page) ---------------

  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.Web.Records.IndexLive

  defp open(account, org_id), do: H.open_socket(H.log_in(account), IndexLive, "/records", org_id)
  defp rows(socket), do: Enum.map(socket.assigns.page.items, & &1.body)

  test "the create event saves in the organisation the gate pinned; a viewer's crafted event is refused", ctx do
    %{member: member, viewer: viewer, org_id: org_id, stranger: stranger} = ctx

    socket = open(member, org_id)
    assert socket.assigns.can_write

    socket =
      H.live_event(IndexLive, "create", %{"record" => %{"body" => "live-body", "secure_body" => @secret, "org_id" => stranger.org.id}}, socket)

    assert socket.assigns.notice == "Record saved."
    assert rows(socket) == ["live-body"]
    assert [%{body: "live-body"}] = notes(org_id)
    assert notes(stranger.org.id) == []

    vsocket = open(viewer, org_id)
    refute vsocket.assigns.can_write
    vsocket = H.live_event(IndexLive, "create", %{"record" => %{"body" => "viewer-live"}}, vsocket)
    assert vsocket.assigns.form_errors == ["You don't have permission to change records."]
    assert length(notes(org_id)) == 1
  end

  test "archive and restore events move a record out of and back into the list", %{owner: owner, org_id: org_id} do
    note = seed_note!(org_id, %{body: "toggle-me"})
    socket = open(owner, org_id)
    assert rows(socket) == ["toggle-me"]

    socket = H.live_event(IndexLive, "archive_record", %{"id" => note.id}, socket)
    assert rows(socket) == []
    assert notes(org_id) == []

    socket = H.live_event(IndexLive, "toggle_archived", %{}, socket)
    assert rows(socket) == ["toggle-me"]

    socket = H.live_event(IndexLive, "restore_record", %{"id" => note.id}, socket)
    assert rows(socket) == []
    assert [%{body: "toggle-me"}] = notes(org_id)
  end

  # -- the mount names the resource, a request never does ----------------------------------------------------------

  test "a mount naming a resource outside its domain serves nothing; one inside it serves the resource" do
    outside = Samen.Web.Mount.new(:records, Samen.WebTest.Docs, Repo, labels: %{records_resource: Samen.WebTest.Crm.Person})
    unnamed = Samen.Web.Mount.new(:records, Samen.WebTest.Docs, Repo)

    assert {:error, :unknown_resource} = Samen.Web.Records.resource(outside)
    assert {:error, :unknown_resource} = Samen.Web.Records.resource(unnamed)
    assert {:ok, Note} = Samen.Web.Records.resource(mount())
  end

  test "the columns and form fields come from the resource: PII included, org_id and id never", _ctx do
    columns = Enum.map(Samen.Web.Records.columns(Note), & &1.name)
    fields = Enum.map(Samen.Web.Records.form_fields(Note), & &1.name)

    assert :secure_body in columns and :body in columns
    assert :secure_body in fields and :body in fields
    refute Enum.any?([:org_id, :id, :inserted_at, :archived_at], &(&1 in columns or &1 in fields))
    assert Enum.find(Samen.Web.Records.columns(Note), &(&1.name == :secure_body)).pii?
  end

  test "an anonymous POST is sent to the login page and writes nothing; the signed-in POST is served", %{owner: owner, org_id: org_id} do
    anon = Plug.Conn.put_private(build_conn(), :plug_skip_csrf_protection, true)
    assert anon |> post("/records", %{"record" => %{"body" => "anon"}}) |> redirected_to() =~ "/login"
    assert notes(org_id) == []

    post_record(log_in(owner), org_id, %{"body" => "signed-in"})
    assert [%{body: "signed-in"}] = notes(org_id)
  end

  test "over a resource whose kernel policy checks only the organisation, a viewer is still refused at the page; a member is served",
       %{viewer: viewer, member: member, org_id: org_id} do
    count = fn ->
      require Ash.Query
      Samen.WebTest.RichTypes.Item |> Ash.Query.filter(org_id == ^org_id) |> Ash.read!(authorize?: false) |> length()
    end

    skip = &Plug.Conn.put_private(&1, :plug_skip_csrf_protection, true)
    viewer_conn = viewer |> log_in() |> skip.()
    assert viewer_conn |> post("/org-only-records?org=#{org_id}", %{"record" => %{"name" => "v"}}) |> response(403)
    assert count.() == 0

    member_conn = member |> log_in() |> skip.()
    assert member_conn |> post("/org-only-records?org=#{org_id}", %{"record" => %{"name" => "m"}}) |> redirected_to() =~ "/org-only-records"
    assert count.() == 1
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

  test "create takes an organisation id and a map only", %{org_id: org_id} do
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)
    none = Process.get(:no_such_key)
    assert_raise FunctionClauseError, fn -> Samen.Web.Records.create(mount(), none, scope, %{}) end
    assert_raise FunctionClauseError, fn -> Samen.Web.Records.create(mount(), org_id, scope, none) end
    assert {:ok, _} = Samen.Web.Records.create(mount(), org_id, scope, %{"body" => "ok"})
  end

  test "a refused value comes back as a value-free message naming the field", %{org_id: org_id} do
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)
    assert {:error, {:invalid, [message]}} = Samen.Web.Records.create(mount(), org_id, scope, %{"body" => "jane.doe@example.com"})
    assert message == "Body is not valid"
    refute message =~ "jane"
    assert notes(org_id) == []
  end

  test "the filter box searches the plain text columns and never the vaulted one", %{org_id: org_id} do
    seed_note!(org_id, %{body: "needle-in-body", secure_body: "plain-secret-1"})
    seed_note!(org_id, %{body: "other", secure_body: "needle-in-secret"})
    scope = Samen.Web.TenantActor.system_scope(mount(), org_id)

    page = Samen.Web.Records.page(mount(), scope, %Samen.Web.ListState{filter: "needle", sort: {:inserted_at, :desc}})
    assert Enum.map(page.items, & &1.body) == ["needle-in-body"]
    assert page.error == nil
  end

  # -- masking: the three proofs for this surface's tenant plane ---------------------------------------------------

  test "masking: tenant clear, operator-without-grant masked, and the mask assertion is refutable" do
    %{org_id: org_id} = context()
    note = seed_note!(org_id, %{secure_body: @secret})
    require Ash.Query

    read =
      Note |> Ash.Query.filter(id == ^note.id) |> Ash.Query.ensure_selected([:secure_body]) |> Ash.read_one!(authorize?: false)

    opts = [repo: Repo, grant: Samen.Web.RecordsSurfaceTest.DenyGrant]
    tenant = resolve_on_plane(read, Note, :tenant, opts)
    operator = resolve_on_plane(read, Note, :operator, opts)

    assert_plane_clear!(tenant.secure_body, @secret)
    assert_plane_masked!(operator.secure_body, @secret)
    assert_masked_dom!(Samen.Web.Records.cell(operator.secure_body), [@secret])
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
