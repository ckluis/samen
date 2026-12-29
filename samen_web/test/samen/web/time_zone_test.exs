defmodule Samen.Web.TimeZoneTest do
  @moduledoc """
  Whose time zone a page, a notice and a digest are in, over real logins and the real router (`Samen.Web.Language`, `Samen.Identity.Reader`).

  A request runs in the process of the test, so the zone it left there is the one its page was in.
  """
  # MUTATION_OWNS: samen_core/lib/samen/identity/reader.ex samen_core/lib/samen/identity/time_zone.ex samen_core/lib/samen/identity/known_time_zone.ex
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest

  alias Samen.Delivery.LocalSink
  alias Samen.Identity.{Reader, TimeZone}
  alias Samen.{Languages, TimeZones}
  alias Samen.Notifications.{Digest, Engine}
  alias Samen.Scopes.Identity
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.OperatorRecordsHarness, as: Console
  alias Samen.WebTest.{Automation, Repo, SpineAccounts}
  alias Samen.WebTest.RoleHarness, as: H

  @moduletag :capture_log
  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings"
  @mods %{user: Identity.User, credential: Identity.Credential, repo: Repo}
  @tokyo "Asia/Tokyo"
  @amsterdam "Europe/Amsterdam"

  setup do
    H.wire_notices()
    H.setup_accounts()
  end

  defp configure(module, value) do
    before = Application.get_env(:samen_core, module)
    Application.put_env(:samen_core, module, value)
    on_exit(fn -> if(before, do: Application.put_env(:samen_core, module, before), else: Application.delete_env(:samen_core, module)) end)
  end

  defp user(account, org_id) do
    require Ash.Query
    Identity.User |> Ash.Query.filter(credential_id == ^account.credential.id and org_id == ^org_id) |> Ash.read_one!(authorize?: false)
  end

  defp org(id), do: Ash.get!(Identity.Org, id, authorize?: false)
  defp lives_in(record, zone), do: record |> Ash.Changeset.for_update(:update, %{time_zone: zone}, authorize?: false) |> Ash.update!()

  # stored without the action, which refuses a name that is no zone
  defp store!(module, id, zone) do
    column = &(module |> Ash.Resource.Info.attribute(&1) |> Map.fetch!(:source))
    sql = "UPDATE #{AshPostgres.DataLayer.Info.table(module)} SET #{column.(:time_zone)} = $1 WHERE #{column.(:id)} = $2"
    %{num_rows: 1} = Repo.query!(sql, [zone, Ecto.UUID.dump!(id)])
  end

  # the zone a request left in the process, which is what its page shows a time in
  defp zone_of(request) do
    TimeZones.put("Pacific/Auckland")
    request.()
    TimeZones.current()
  end

  defp page(login, org_id, path \\ @path), do: Browser.open(login, "#{path}?org=#{org_id}")
  defp crafted(login, path, params), do: login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post(path, params)

  describe "what is stored" do
    test "a person's own zone comes first, then the organization's, then the app's; a name that is no zone is as none", ctx do
      user = user(ctx.member, ctx.org_id)
      person = {:credential, ctx.member.credential.id}
      zone = fn -> TimeZone.of_person(@mods, person, ctx.org_id) end
      assert zone.() == "Etc/UTC"

      lives_in(org(ctx.org_id), @amsterdam)
      assert {zone.(), TimeZone.of_organization(@mods, ctx.org_id), TimeZone.of_recipient(ctx.org_id)} == {@amsterdam, @amsterdam, @amsterdam}

      lives_in(user, @tokyo)
      assert {zone.(), TimeZone.of_recipient(ctx.org_id, user.id)} == {@tokyo, @tokyo}
      # somebody else in the organization, and somebody who is no user of it, keep its default
      assert TimeZone.of_person(@mods, {:credential, ctx.admin.credential.id}, ctx.org_id) == @amsterdam
      assert TimeZone.of_recipient(ctx.org_id, Ash.UUID.generate()) == @amsterdam

      store!(Identity.User, user.id, "Mars/Base")
      assert zone.() == @amsterdam
      store!(Identity.Org, ctx.org_id, "Mars/Base")
      assert zone.() == "Etc/UTC"
    end

    test "language and zone are chosen apart, and one read answers for both", ctx do
      configure(Languages, offered: ["en", "nl"])
      user = user(ctx.member, ctx.org_id)
      lives_in(org(ctx.org_id), @amsterdam)
      user |> Ash.Changeset.for_update(:update, %{language: "nl"}, authorize?: false) |> Ash.update!()

      {reader, queries} = queries(fn -> Reader.of_person(@mods, {:credential, ctx.member.credential.id}, ctx.org_id) end)
      assert {reader, queries} == {%{language: "nl", time_zone: @amsterdam}, 2}
      assert Reader.as(reader, fn -> {Languages.current(), TimeZones.current()} end) == {"nl", @amsterdam}
      assert {Languages.current(), TimeZones.current()} == {"en", "Etc/UTC"}
    end

    test "a read that fails is reported by name and gives the app's default", ctx do
      log = capture_log(fn -> assert TimeZone.of_person(%{user: Samen.WebTest.NoSuchUser}, {:credential, ctx.member.credential.id}, ctx.org_id) == "Etc/UTC" end)
      assert log =~ "person_language"
    end
  end

  defp queries(fun) do
    me = self()
    :telemetry.attach("zone-queries", Repo.config()[:telemetry_prefix] ++ [:query], fn _, _, _, _ -> if(self() == me, do: send(me, :query)) end, nil)
    result = fun.()
    :telemetry.detach("zone-queries")
    {result, drain(0)}
  end

  defp drain(count) do
    receive do
      :query -> drain(count + 1)
    after
      0 -> count
    end
  end

  describe "a page" do
    test "is in the zone of the person who looks at it, in the live render too, and in the organization's for who chose none", ctx do
      lives_in(org(ctx.org_id), @amsterdam)
      lives_in(user(ctx.member, ctx.org_id), @tokyo)

      for {who, zone} <- [{ctx.member, @tokyo}, {ctx.viewer, @amsterdam}] do
        login = H.log_in(who)
        assert zone_of(fn -> page(login, ctx.org_id) end) == zone
        assert zone_of(fn -> page(login, ctx.org_id, "/crm/contacts") end) == zone
        assert zone_of(fn -> H.live_socket(login, Samen.Web.Settings.ProfileLive, @path, ctx.org_id) end) == zone
      end

      login = H.log_in(ctx.member)
      assert zone_of(fn -> page(login, ctx.org_id, @path <> "/security/password") end) == @tokyo
    end

    test "is in it with two languages as well, and before sign-in in the app's", ctx do
      configure(Languages, offered: ["en", "nl"])
      lives_in(user(ctx.member, ctx.org_id), @tokyo)
      assert zone_of(fn -> ctx.member |> H.log_in() |> page(ctx.org_id) end) == @tokyo
      assert zone_of(fn -> build_conn() |> get("/login") |> html_response(200) end) == "Etc/UTC"
      configure(TimeZones, default: @amsterdam)
      assert zone_of(fn -> build_conn() |> get("/login") |> html_response(200) end) == @amsterdam
    end

    test "of an operator is in the operator's own, on a customer's records too" do
      %{operator: operator, a: customer} = Console.setup_people()
      lives_in(user(operator, operator.org.id), @tokyo)
      lives_in(org(customer.org.id), @amsterdam)
      login = Console.log_in(operator)
      assert zone_of(fn -> Console.dead_render(login, customer.org.id) end) == @tokyo
    end
  end

  describe "choosing" do
    test "a person chooses on the profile, with one language too, and goes back to the default of the organization", ctx do
      login = H.log_in(ctx.member)
      html = login |> page(ctx.org_id) |> Browser.submit("time-zone-form-person", %{"time_zone" => @tokyo}) |> Browser.follow()
      assert html =~ "The time zone was saved."
      assert html =~ ~r/<option value="Asia\/Tokyo"[^>]* selected/
      refute html =~ "settings-language"
      assert user(ctx.member, ctx.org_id).time_zone == @tokyo

      login |> page(ctx.org_id) |> Browser.submit("time-zone-form-person", %{"time_zone" => ""})
      assert user(ctx.member, ctx.org_id).time_zone == nil
    end

    test "an admin chooses the default of the organization; a member has no such form, and a post of theirs changes nothing", ctx do
      served = ctx.admin |> H.log_in() |> page(ctx.org_id)
      assert served |> Browser.submit("time-zone-form-organization", %{"time_zone" => @amsterdam}) |> Browser.follow() =~ "The time zone was saved."
      assert org(ctx.org_id).time_zone == @amsterdam

      login = H.log_in(ctx.member)
      html = login |> page(ctx.org_id) |> html_response(200)
      assert Browser.form(html, "time-zone-form-person")
      refute Browser.form(html, "time-zone-form-organization")
      assert login |> crafted(@path <> "/time-zone/organization", %{"org" => ctx.org_id, "time_zone" => @tokyo}) |> Browser.follow() =~ "The time zone was not saved"
      assert org(ctx.org_id).time_zone == @amsterdam
    end

    test "a name that is no zone is refused, and an older name that is stored is shown as chosen", ctx do
      login = H.log_in(ctx.owner)

      for {path, stored} <- [{"/time-zone", fn -> user(ctx.owner, ctx.org_id).time_zone end}, {"/time-zone/organization", fn -> org(ctx.org_id).time_zone end}] do
        assert login |> crafted(@path <> path, %{"org" => ctx.org_id, "time_zone" => "Mars/Base"}) |> Browser.follow() =~ "The time zone was not saved"
        assert stored.() == nil
        # CONTROL: the same post with one that is
        crafted(login, @path <> path, %{"org" => ctx.org_id, "time_zone" => @tokyo})
        assert stored.() == @tokyo
      end

      store!(Identity.User, user(ctx.owner, ctx.org_id).id, "Asia/Calcutta")
      assert login |> page(ctx.org_id) |> html_response(200) =~ ~r/<option value="Asia\/Calcutta"[^>]* selected/
    end

    test "nobody chooses in an organization they are not in, and there is no choice on the operator plane", ctx do
      other = SpineAccounts.register!()
      login = H.log_in(ctx.member)
      crafted(login, @path <> "/time-zone", %{"org" => other.org.id, "user" => user(ctx.owner, ctx.org_id).id, "time_zone" => @tokyo})
      assert {user(ctx.owner, ctx.org_id).time_zone, user(other, other.org.id).time_zone, org(other.org.id).time_zone} == {nil, nil, nil}

      owner = H.log_in(ctx.owner)
      assert owner |> crafted("/operator-settings/time-zone", %{"time_zone" => @tokyo}) |> response(403)
      assert owner |> crafted("/operator-settings/time-zone/organization", %{"time_zone" => @tokyo}) |> response(403)
    end
  end

  describe "what is written for somebody" do
    test "a notice is worded in the zone of who gets it, whatever that of the process is", ctx do
      lives_in(org(ctx.org_id), @amsterdam)
      member = lives_in(user(ctx.member, ctx.org_id), @tokyo)
      TimeZones.put("Pacific/Auckland")
      words = fn -> Samen.Format.datetime(~U[2026-12-26 16:00:00Z], zone_name: true) end
      test = self()

      for id <- [member.id, user(ctx.viewer, ctx.org_id).id],
          do: assert({:ok, _} = Engine.notify(%{org_id: ctx.org_id, recipient_id: id, event_type: "t", rendered_body: fn -> tap(words.(), &send(test, {:said, &1})) end}))

      assert_received {:said, "2026-12-27 01:00 JST"}
      assert_received {:said, "2026-12-26 17:00 CET"}
      assert TimeZones.current() == "Pacific/Auckland"
    end

    test "a digest is due in the morning of who gets it; a zone set for the digest alone comes first", ctx do
      [member, viewer, admin] = for account <- [ctx.member, ctx.viewer, ctx.admin], do: user(account, ctx.org_id)
      # 5:00 UTC is 14:00 in Tokyo and 7:00 in Amsterdam; the viewer has no zone and is in UTC
      for person <- [member, admin], do: lives_in(person, @tokyo)
      digest_in(ctx.org_id, admin.id, @amsterdam)
      for person <- [member, viewer, admin], do: {:ok, _} = Engine.notify(%{org_id: ctx.org_id, recipient_id: person.id, event_type: "t", rendered_body: "x"})

      loader = fn _org_id, id -> {:ok, %{struct: Ash.get!(Identity.User, id, load: [:emails, :handle], authorize?: false), resource: Identity.User}} end
      done = Digest.run(~U[2027-01-04 05:00:00Z], recipient_loader: loader, render_opts: [repo: Repo, name_field: :handle], fallback_adapter: LocalSink, env: :test)
      outcome = fn person -> Enum.find_value(done, fn row -> if(elem(row, 2) == person.id, do: elem(row, 0)) end) end
      assert {outcome.(member), outcome.(viewer), outcome.(admin)} == {:sent, :skipped, :skipped}
    end
  end

  defp digest_in(org_id, recipient_id, zone) do
    Samen.Scopes.Primitives.NotificationPreference
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, recipient_id: recipient_id, event_type: "__digest__", digest_timezone: zone})
    |> Ash.create!(authorize?: false)
  end

  test "a new schedule gets the zone of its organization, and a later change of that zone does not move it", ctx do
    lives_in(org(ctx.org_id), @tokyo)
    new = %{org_id: ctx.org_id, name: "w", trigger_kind: :schedule, schedule_cron: "0 9 * * *", owner_id: user(ctx.owner, ctx.org_id).id}
    wf = Automation.Workflow |> Ash.Changeset.for_create(:create, new, authorize?: false) |> Ash.create!()
    assert {wf.schedule_time_zone, wf.next_fire_at.hour} == {@tokyo, 0}

    lives_in(org(ctx.org_id), @amsterdam)
    renamed = wf |> Ash.Changeset.for_update(:update, %{name: "x", schedule_cron: "0 10 * * *"}, authorize?: false) |> Ash.update!()
    assert {renamed.schedule_time_zone, renamed.next_fire_at.hour} == {@tokyo, 1}
  end
end
