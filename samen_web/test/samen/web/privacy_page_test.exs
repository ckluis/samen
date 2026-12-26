defmodule Samen.Web.PrivacyPageTest do
  @moduledoc """
  Export and erasure from the settings (`/settings/privacy`): real logins, the real router and the CSRF-protected pipeline of
  a generated app. The forms are read off the served HTML and submitted the way a browser with no script would.

  Every refusal is paired with the same request by somebody who may make it, and the names carry the three masking proofs.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2]
  import Samen.VaultTokenAssert

  require Ash.Query

  alias Samen.AuditChain.Entry
  alias Samen.Erasure.RequestWorker
  alias Samen.Web.Plane
  alias Samen.Web.Settings.{Privacy, PrivacyErasuresLive, PrivacyLive, PrivacyRecordLive}
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.Scopes.Identity
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/privacy"
  @person "Samen.Scopes.Crm.Person"

  setup do
    before = for key <- [:host_domains, :kms_key_backup_retention_days], do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :host_domains, [Samen.Scopes.Crm, Identity])

    on_exit(fn ->
      for {key, was} <- before do
        case was do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    ctx = H.setup_accounts()
    Map.put(ctx, :zoe, contact(ctx.org_id, "Zoe", "Zander"))
  end

  # -- harness -----------------------------------------------------------------------------------------------------

  defp contact(org_id, first, last) do
    Samen.Scopes.Crm.Person
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, full_name: %{first: first, last: last}, emails: [%{address: "#{String.downcase(first)}@example.test"}]})
    |> Ash.create!(authorize?: false)
  end

  defp url(ctx, sub, params), do: "#{@path}#{sub}?#{URI.encode_query(Map.merge(%{"org" => ctx.org_id}, params))}"
  defp page(login, ctx, sub, params \\ %{}), do: Browser.open(login, url(ctx, sub, params))
  defp text(html), do: html |> String.replace(~r/<[^>]*>/, " ") |> String.replace(~r/\s+/, " ")

  # A request somebody builds by hand, with the CSRF check out of the way: only the authority check is left.
  defp crafted(login, path, params), do: login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post(path, params)

  defp events(id, type), do: Repo.all(from(e in Entry, where: e.subject_id == ^id and e.event_type == ^type))
  defp jobs(id), do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(RequestWorker) and fragment("?->>'subject_id' = ?", j.args, ^id)))
  defp work(id), do: id |> jobs() |> List.last() |> RequestWorker.perform()

  defp open(login, view, sub, ctx, extra \\ %{}), do: H.open_socket(login, view, @path <> sub, ctx.org_id, extra)

  defp dom(view, socket), do: socket.assigns |> view.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

  # The same page on the operator plane, for an operator who holds an open session for the organisation.
  defp on_operator_plane(view, socket, ctx, extra \\ %{}) do
    if Repo.aggregate(Samen.Impersonation.Session, :count) == 0, do: open_impersonation!("op-1", ctx.org_id)
    ref = {:operator, "op-1"}
    mount = %{socket.assigns.samen_mount | plane: Plane.operator("op-1", ctx.org_id, "sess-1")}
    socket = Phoenix.Component.assign(socket, samen_mount: mount, samen_principal_ref: ref, samen_authorized_orgs: ref)
    socket = H.navigate(view, socket, extra)
    assert socket.assigns.acting_scope.actor.plane == :operator
    socket
  end

  defp grant!(ctx) do
    alias Samen.Reveal.Grants
    {:ok, asked} = Grants.request(%{subject_id: ctx.zoe.id, requestor_id: "op-1", reason: "ticket 4242", org_id: ctx.org_id, resource: @person, repo: Repo})
    {:ok, _} = Grants.approve(asked.id, %{granted_by: "somebody-else", org_id: ctx.org_id, repo: Repo})
  end

  # -- finding a person ----------------------------------------------------------------------------------------------

  test "an owner and an admin find people of their organisation by kind, and nobody of another", ctx do
    other = SpineAccounts.register!()
    stranger = contact(other.org.id, "Stranger", "Danger")

    for account <- [ctx.owner, ctx.admin] do
      html = account |> H.log_in() |> page(ctx, "", %{"kind" => @person}) |> html_response(200)
      assert html =~ "Zoe Zander"
      assert html =~ "zoe@example.test"
      assert html =~ "privacy-row-#{ctx.zoe.id}"
      refute html =~ stranger.id
      refute html =~ "Danger"
      assert text(html) =~ "Person (Crm)"
      refute_vault_token(html)
    end

    login = H.log_in(other)
    assert login |> Browser.open("#{@path}?org=#{other.org.id}&kind=#{@person}") |> html_response(200) =~ "Danger"
    # a kind that is none is the first kind
    assert login |> Browser.open("#{@path}?org=#{other.org.id}&kind=Elixir.System") |> html_response(200) =~ "privacy-table"
  end

  test "a member and a viewer are told it is an admin's: nobody is named on any of the pages", ctx do
    for account <- [ctx.member, ctx.viewer] do
      login = H.log_in(account)

      for sub <- ["", "/erasures", "/#{ctx.zoe.id}"] do
        html = login |> page(ctx, sub, %{"kind" => @person}) |> html_response(200)
        assert html =~ "privacy-admin-only"
        refute html =~ "Zander"
        refute html =~ "zoe@example.test"
        refute html =~ ~s(<form id="privacy)
      end
    end

    assert ctx.admin |> H.log_in() |> page(ctx, "/#{ctx.zoe.id}") |> html_response(200) =~ "Zoe Zander"
  end

  test "a search finds by name or address and stands in no address and no log", ctx do
    contact(ctx.org_id, "Bob", "Berg")
    login = H.log_in(ctx.admin)
    socket = open(login, PrivacyLive, "", ctx, %{"kind" => @person})
    assert length(socket.assigns.rows) == 2

    {found, log} =
      ExUnit.CaptureLog.with_log(fn ->
        for q <- ["zander", "ZOE@"] do
          found = H.live_event(PrivacyLive, "search", %{"q" => q}, socket)
          assert Enum.map(found.assigns.rows, & &1.id) == [ctx.zoe.id]
          found
        end
        |> hd()
      end)

    refute log =~ "zander"
    assert dom(PrivacyLive, found) =~ "All 2 records searched."
    assert PrivacyLive.__live__().log == false

    # a browser without a script posts the form: it is told, and the text goes nowhere
    answered = login |> page(ctx, "", %{"kind" => @person}) |> html_response(200)
    assert Browser.form(answered, "privacy-search") =~ ~s(method="post")
    conn = crafted(login, "#{@path}/search", %{"org" => ctx.org_id, "q" => "zander"})
    assert redirected_to(conn) =~ url(ctx, "", %{"status" => "needs_script"}) <> "&signed="
    assert Browser.follow(conn) =~ "Searching needs JavaScript"

    empty = H.live_event(PrivacyLive, "search", %{"q" => " "}, found)
    assert length(empty.assigns.rows) == 2 and empty.assigns.q == nil
  end

  test "a person who is no admin any more searches nothing on a page still open", ctx do
    socket = open(H.log_in(ctx.admin), PrivacyLive, "", ctx, %{"kind" => @person})
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
    after_event = H.live_event(PrivacyLive, "search", %{"q" => "zander"}, socket)
    assert after_event.assigns.rows == []
    refute dom(PrivacyLive, after_event) =~ "Zander"
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
    assert [_] = H.live_event(PrivacyLive, "search", %{"q" => "zander"}, socket).assigns.rows
  end

  test "a failed read is an error state, never an empty list", ctx do
    login = H.log_in(ctx.admin)
    inject_read_faults([:settings_privacy_people, :settings_privacy_record, :settings_privacy_erasures])

    for sub <- ["", "/#{ctx.zoe.id}", "/erasures"] do
      html = login |> page(ctx, sub, %{"kind" => @person}) |> html_response(200)
      assert html =~ "privacy-unavailable"
      refute html =~ "privacy-empty"
      refute html =~ "privacy-not-found"
    end

    clear_read_faults()
    for sub <- ["", "/#{ctx.zoe.id}", "/erasures"], do: refute(login |> page(ctx, sub, %{"kind" => @person}) |> html_response(200) =~ "privacy-unavailable")
  end

  # -- one record ----------------------------------------------------------------------------------------------------

  test "the page of a record says what an export holds and leaves out, and looking at it is no export", ctx do
    login = H.log_in(ctx.admin)
    html = login |> page(ctx, "/#{ctx.zoe.id}") |> html_response(200)
    [holds] = Regex.run(~r/<ul id="privacy-holds">.*?<\/ul>/s, html)
    assert holds =~ "Full name" and holds =~ "Emails"
    [left_out] = Regex.run(~r/<ul id="privacy-left-out">.*?<\/ul>/s, html)
    assert left_out =~ "<li>"
    assert events(ctx.zoe.id, "dsar_export") == []

    other = SpineAccounts.register!()
    stranger = contact(other.org.id, "Stranger", "Danger")

    for id <- [stranger.id, Ecto.UUID.generate(), "no-id"] do
      html = login |> page(ctx, "/#{id}") |> html_response(200)
      assert html =~ "There is no such record in this organisation."
      refute html =~ "Danger"
      refute html =~ "privacy-erase-form"
    end
  end

  test "an admin downloads the export: the file itself, kept nowhere, and on the audit trail", ctx do
    login = H.log_in(ctx.admin)
    answered = login |> page(ctx, "/#{ctx.zoe.id}") |> Browser.submit("privacy-export-form", %{})
    body = response(answered, 200)
    assert get_resp_header(answered, "content-disposition") == [~s(attachment; filename="personal-data-#{ctx.zoe.id}.json")]
    assert get_resp_header(answered, "cache-control") == ["no-store"]
    assert [type] = get_resp_header(answered, "content-type")
    assert type =~ "application/json"

    file = Jason.decode!(body)
    values = Map.new(file["personal_data"], &{&1["field"], &1["value"]})
    assert %{"first" => "Zoe", "last" => "Zander"} = values["full_name"]
    assert [%{"address" => "zoe@example.test"}] = values["emails"]
    assert file["not_included"] != []
    refute_vault_token(body)

    assert [%Entry{org_id: org_id, actor_id: actor}] = events(ctx.zoe.id, "dsar_export")
    assert org_id == ctx.org_id
    assert actor == SpineAccounts.user_id(ctx.admin, ctx.org_id)
  end

  test "an export that cannot be recorded is not given", ctx do
    login = H.log_in(ctx.admin)
    Repo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_gone")
    conn = crafted(login, "#{@path}/#{ctx.zoe.id}/export", %{"org" => ctx.org_id})
    assert response(conn, 503) =~ "could not be done right now"
    refute conn.resp_body =~ "Zander"
    Repo.query!("ALTER TABLE aud_chain_gone RENAME TO aud_chain")
    assert login |> crafted("#{@path}/#{ctx.zoe.id}/export", %{"org" => ctx.org_id}) |> response(200) =~ "Zander"
  end

  # -- erasing ---------------------------------------------------------------------------------------------------------

  test "an erasure needs the words of this record, runs in the background, and its state is shown to its end", ctx do
    login = H.log_in(ctx.admin)
    other = contact(ctx.org_id, "Bob", "Berg")
    words = Privacy.words(ctx.zoe.id)
    assert words == "ERASE " <> String.slice(ctx.zoe.id, -8, 8)
    assert login |> page(ctx, "/#{ctx.zoe.id}") |> html_response(200) =~ words

    for typed <- ["", "ERASE", Privacy.words(other.id)] do
      answered = login |> page(ctx, "/#{ctx.zoe.id}") |> Browser.submit("privacy-erase-form", %{"typed" => typed})
      assert Browser.follow(answered) =~ "The words did not match. Nothing was erased."
    end

    assert jobs(ctx.zoe.id) == [] and events(ctx.zoe.id, "erasure_requested") == []

    answered = login |> page(ctx, "/#{ctx.zoe.id}") |> Browser.submit("privacy-erase-form", %{"typed" => " #{String.downcase(words)} "})
    html = Browser.follow(answered)
    assert html =~ "The erasure was asked for."
    assert text(html) =~ "waits for its turn"
    refute html =~ "privacy-erase-form"
    assert [%Entry{actor_id: actor}] = events(ctx.zoe.id, "erasure_requested")
    assert actor == SpineAccounts.user_id(ctx.admin, ctx.org_id)

    assert :ok = work(ctx.zoe.id)
    html = login |> page(ctx, "/erasures") |> html_response(200)
    assert html =~ ctx.zoe.id
    refute html =~ other.id
    assert text(html) =~ "The key is destroyed, and no backup holds it any more."

    record = login |> page(ctx, "/#{ctx.zoe.id}") |> html_response(200)
    refute record =~ "Zander"
    assert login |> page(ctx, "", %{"kind" => @person}) |> html_response(200) =~ "Bob Berg"
  end

  test "somebody who is still a member is not erased; once removed, they are", ctx do
    login = H.log_in(ctx.owner)
    user = SpineAccounts.user_id(ctx.member, ctx.org_id)
    html = login |> page(ctx, "/#{user}") |> html_response(200)
    assert html =~ "still a member of the organisation"
    refute html =~ "privacy-erase-form"
    params = %{"org" => ctx.org_id, "typed" => Privacy.words(user)}
    conn = crafted(login, "#{@path}/#{user}/erase", params)
    assert redirected_to(conn) =~ "status=still_member"
    assert jobs(user) == []

    # a member who is suspended is a member
    set_status(ctx, user, "suspended")
    assert login |> crafted("#{@path}/#{user}/erase", params) |> redirected_to() =~ "status=still_member"

    remove(ctx, user)
    assert login |> crafted("#{@path}/#{user}/erase", params) |> redirected_to() =~ "status=asked"

    # invited again before the job ran: the job asks the rule too
    back_in(ctx, user)
    assert {:cancel, :still_member} = work(user)
    assert login |> page(ctx, "/erasures") |> html_response(200) |> text() =~ "a member of the organisation again"
  end

  defp membership(ctx, user), do: Identity.Membership |> Ash.Query.filter(user_id == ^user and org_id == ^ctx.org_id) |> Ash.read_one!(authorize?: false)
  defp set_status(ctx, user, status), do: ctx |> membership(user) |> Ash.Changeset.for_update(:update, %{status: status}) |> Ash.update!(authorize?: false)
  defp remove(ctx, user), do: set_status(ctx, user, "removed")
  defp back_in(ctx, user), do: set_status(ctx, user, "active")

  test "a member, a viewer, a stranger and nobody cannot export or erase by a request of their own making", ctx do
    params = %{"org" => ctx.org_id, "typed" => Privacy.words(ctx.zoe.id), "user" => SpineAccounts.user_id(ctx.admin, ctx.org_id)}

    for account <- [ctx.member, ctx.viewer], login = H.log_in(account), what <- ["export", "erase"] do
      conn = crafted(login, "#{@path}/#{ctx.zoe.id}/#{what}", params)
      assert response(conn, 403) =~ "admin role"
    end

    outsider = SpineAccounts.register!()
    login = H.log_in(outsider)

    for what <- ["export", "erase"] do
      conn = crafted(login, "#{@path}/#{ctx.zoe.id}/#{what}", params)
      refute conn.resp_body =~ "Zander"
      assert conn.status in [302, 403]
      nobody = build_conn() |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("#{@path}/#{ctx.zoe.id}/#{what}", params)
      assert redirected_to(nobody) =~ "/login"
    end

    assert jobs(ctx.zoe.id) == [] and events(ctx.zoe.id, "dsar_export") == []
    assert ctx.admin |> H.log_in() |> crafted("#{@path}/#{ctx.zoe.id}/erase", params) |> redirected_to() =~ "status=asked"
  end

  test "both writes need the CSRF token of the page", ctx do
    login = H.log_in(ctx.admin)

    for what <- ["export", "erase"] do
      assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
        login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> post("#{@path}/#{ctx.zoe.id}/#{what}", %{"org" => ctx.org_id, "typed" => Privacy.words(ctx.zoe.id)})
      end
    end

    assert jobs(ctx.zoe.id) == []
  end

  test "none of the pages is recorded for a session replay", ctx do
    login = H.log_in(ctx.admin)

    for {view, sub} <- [{PrivacyLive, ""}, {PrivacyRecordLive, "/:id"}, {PrivacyErasuresLive, "/erasures"}] do
      socket = open(login, view, sub, ctx, %{"id" => ctx.zoe.id})
      hook = %{id: :samen_replay, stage: :after_render, function: & &1}
      lifecycle = %Phoenix.LiveView.Lifecycle{after_render: [hook]}
      private = Map.merge(socket.private, %{samen_replay: %{state: :pending, tries: 0, keep: nil}, lifecycle: lifecycle})
      session = Map.put(login.session, "samen_mount", Samen.Web.Mount.to_session(socket.assigns.samen_mount))
      {:ok, mounted} = view.mount(%{"org" => ctx.org_id, "id" => ctx.zoe.id}, session, %{socket | private: private})
      assert mounted.private[:samen_replay][:state] == :off
      assert mounted.private.lifecycle.after_render == []
    end
  end

  # -- the words of the states ------------------------------------------------------------------------------------------

  test "only an erasure no backup can undo is called complete" do
    done = %{state: :done, outcome: "shredded", backups: :complete, overdue: false, reason: nil}
    assert {"complete", _} = Privacy.state_words(done)

    for backups <- [{:pending, ~U[2027-01-02 03:04:00Z]}, :retention_not_declared, :key_folder_open, {:error, :unavailable}, :not_destroyed] do
      {short, sentence} = Privacy.state_words(%{done | backups: backups})
      refute short =~ "complete"
      assert sentence =~ "can no longer read the fields"
    end

    assert {_, sentence} = Privacy.state_words(%{done | backups: {:pending, ~U[2027-01-02 03:04:00Z]}})
    assert sentence =~ "2027-01-02 03:04 UTC"

    for outcome <- ["absent", "key_lost"], do: refute(elem(Privacy.state_words(%{done | outcome: outcome}), 0) =~ "complete")
    for {state, word} <- [unfinished: "not finished", stopped: "stopped", refused: "not done"], do: assert(elem(Privacy.state_words(%{done | state: state}), 0) =~ word)
    assert {"waiting", _} = Privacy.state_words(%{done | state: :waiting})
    assert {"waiting too long", _} = Privacy.state_words(%{done | state: :waiting, overdue: true})
  end

  # -- the operator plane -----------------------------------------------------------------------------------------------

  describe "masking" do
    test "GREEN: the organisation reads the name; RED: an operator without a grant reads ••••, with a grant the name; TWIN: the scan sees a leak", ctx do
      login = H.log_in(ctx.admin)
      extra = %{"kind" => @person, "id" => ctx.zoe.id}

      for {view, sub} <- [{PrivacyLive, ""}, {PrivacyRecordLive, "/:id"}] do
        socket = open(login, view, sub, ctx, extra)
        clear = dom(view, socket)
        assert clear =~ "Zoe Zander"
        refute_vault_token(clear)

        masked = dom(view, on_operator_plane(view, socket, ctx, extra))
        assert_masked_dom!(masked, ["Zoe", "Zander", "zoe@example.test"])
        assert masked =~ "tenant-plane actions"
        refute masked =~ ~s(<form id="privacy)
        assert_leak_detected!(String.replace(masked, mask(), "Zoe Zander"), "Zander")
      end

      grant!(ctx)

      for {view, sub} <- [{PrivacyLive, ""}, {PrivacyRecordLive, "/:id"}] do
        granted = dom(view, on_operator_plane(view, open(login, view, sub, ctx, extra), ctx, extra))
        assert granted =~ "Zoe Zander"
        refute granted =~ ~s(<form id="privacy)
      end
    end

    test "who asked for an erasure is masked for an operator", ctx do
      # an app whose settings name the domain that keeps Billing and Support: its people are in the framework's Identity
      Application.put_env(:samen_core, :host_domains, [Samen.Scopes.Crm, Samen.WebTest.Operator, Identity])
      login = H.log_in(ctx.admin)
      user = SpineAccounts.user_id(ctx.admin, ctx.org_id)
      Identity.User |> Ash.get!(user, authorize?: false) |> Ash.Changeset.for_update(:update, %{full_name: %{first: "Adelheid", last: "Admiral"}}) |> Ash.update!(authorize?: false)
      crafted(login, "#{@path}/#{ctx.zoe.id}/erase", %{"org" => ctx.org_id, "typed" => Privacy.words(ctx.zoe.id)})
      socket = open(login, PrivacyErasuresLive, "/erasures", ctx)
      # the table only: the sidebar of this built socket names the person who logged in
      table = &hd(Regex.run(~r/<table id="privacy-erasures".*?<\/table>/s, dom(PrivacyErasuresLive, &1)))
      assert table.(socket) =~ "Adelheid Admiral"
      masked = table.(on_operator_plane(PrivacyErasuresLive, socket, ctx))
      assert_masked_dom!(masked, ["Adelheid", "Admiral"])
      assert masked =~ ctx.zoe.id
      assert_leak_detected!(String.replace(masked, mask(), "Adelheid Admiral"), "Adelheid")
    end

    test "an operator cannot search, export or erase, whatever the request says", ctx do
      login = H.log_in(ctx.admin)
      extra = %{"kind" => @person}
      socket = on_operator_plane(PrivacyLive, open(login, PrivacyLive, "", ctx, extra), ctx, extra)
      refute dom(PrivacyLive, socket) =~ "privacy-search"
      assert H.live_event(PrivacyLive, "search", %{"q" => "zoe"}, socket).assigns.rows == []

      for what <- ["export", "erase"] do
        conn = crafted(login, "/operator-settings/privacy/#{ctx.zoe.id}/#{what}", %{"org" => ctx.org_id, "typed" => Privacy.words(ctx.zoe.id)})
        assert response(conn, 403) =~ "tenant-plane actions"
      end

      party = %{ref: {:user, SpineAccounts.user_id(ctx.admin, ctx.org_id)}, session_ids: []}
      mount = socket.assigns.samen_mount
      assert {:error, :operator_plane} = Privacy.export(mount, ctx.org_id, party, ctx.zoe.id)
      assert {:error, :operator_plane} = Privacy.erase(mount, ctx.org_id, party, ctx.zoe.id, Privacy.words(ctx.zoe.id))
      assert jobs(ctx.zoe.id) == []
    end
  end
end
