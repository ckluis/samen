defmodule Samen.Web.LanguagesOfMailsTest do
  @moduledoc """
  Whose language the mails and the notices are in that no request of a person asked for (`Samen.Identity.Language.of_recipient/2`): that of the
  person who receives them, and the organization's default for somebody without an account and for the organization itself.

  The app of these tests offers `en_XA`, whose texts are English in brackets. The process that sends is in Dutch throughout, which no text may take.
  """
  # MUTATION_OWNS: samen_core/lib/samen/identity/language.ex
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog

  alias Samen.Delivery.{AuthMailer, LocalSink}
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Identity.{ActiveMember, Language}
  alias Samen.Languages
  alias Samen.Marketing.Unsubscribe
  alias Samen.Notifications.{Digest, Engine}
  alias Samen.Scopes.{Identity, Marketing}
  alias Samen.Scopes.Support.CsatSurvey
  alias Samen.WebTest.{Repo, Support}
  alias Samen.WebTest.RoleHarness, as: H

  @moduletag :capture_log

  setup do
    configure(Languages, offered: ["en", "nl", "en_XA"])
    configure(EmailWorker, adapter: LocalSink)
    configure(AuthMailer, base_url: "https://app.example.test")
    configure(Unsubscribe, paths: %{Marketing => "/unsubscribe"})
    H.wire_notices()
    ctx = H.setup_accounts()
    Gettext.put_locale("nl")
    Map.merge(ctx, %{member_id: user(ctx.member, ctx.org_id).id, viewer_id: user(ctx.viewer, ctx.org_id).id})
  end

  defp configure(module, value) do
    before = Application.get_env(:samen_core, module)
    if value, do: Application.put_env(:samen_core, module, value), else: Application.delete_env(:samen_core, module)
    on_exit(fn -> if(before, do: Application.put_env(:samen_core, module, before), else: Application.delete_env(:samen_core, module)) end)
  end

  defp user(account, org_id) do
    require Ash.Query
    Identity.User |> Ash.Query.filter(credential_id == ^account.credential.id and org_id == ^org_id) |> Ash.read_one!(authorize?: false)
  end

  defp speaks(module, id, language), do: module |> Ash.get!(id, authorize?: false) |> Ash.Changeset.for_update(:update, %{language: language}) |> Ash.update!(authorize?: false)

  defp sent, do: hd(LocalSink.messages())

  defp lifecycle(org_id, recipient_id) do
    args = %{"send_id" => Ash.UUID.generate(), "org_id" => org_id, "subscriber_id" => recipient_id, "event" => "trial_ending"}
    assert :ok = EmailWorker.perform(%Oban.Job{args: args})
    sent().subject
  end

  defp notice(org_id, recipient_id) do
    request = %{org_id: org_id, recipient_id: recipient_id, event_type: "t", rendered_body: fn -> Gettext.dgettext(Samen.Gettext, "mail", "Sign in") end}
    assert {:ok, notice} = Engine.notify(request)
    body(notice)
  end

  # what the person it is for reads
  defp body(notice) do
    notice = Ash.load!(notice, [:rendered_body], authorize?: false)
    [read] = Samen.Api.PiiResolution.resolve([notice], Samen.Scopes.Primitives.Notification, %{plane: :tenant}, repo: Repo)
    read.rendered_body
  end

  test "a lifecycle mail is in the language of the person it goes to, and in the organization's default for a customer", ctx do
    speaks(Identity.User, ctx.member_id, "en_XA")
    assert lifecycle(ctx.org_id, ctx.member_id) == "[Your trial is ending soon]"
    # CONTROL: a colleague who chose nothing, in an organization without a default
    assert lifecycle(ctx.org_id, ctx.viewer_id) == "Your trial is ending soon"

    speaks(Identity.Org, ctx.org_id, "en_XA")
    speaks(Identity.User, ctx.member_id, "en")
    assert lifecycle(ctx.org_id, Ash.UUID.generate()) == "[Your trial is ending soon]"
    assert lifecycle(ctx.org_id, ctx.member_id) == "Your trial is ending soon"
    assert Languages.current() == "nl"
  end

  test "a notice is worded in the language of who receives it; a text that is no function is stored as it is", ctx do
    speaks(Identity.User, ctx.member_id, "en_XA")
    assert notice(ctx.org_id, ctx.member_id) == "[Sign in]"
    assert notice(ctx.org_id, ctx.viewer_id) == "Sign in"

    # one to the whole organization
    speaks(Identity.Org, ctx.org_id, "en_XA")
    assert notice(ctx.org_id, ctx.org_id) == "[Sign in]"

    assert {:ok, notice} = Engine.notify(%{org_id: ctx.org_id, recipient_id: ctx.member_id, event_type: "t", rendered_body: "as it is"})
    assert body(notice) == "as it is"
  end

  test "a notice about the sign-in of a person is in that person's language", ctx do
    {:ok, %{user_id: told}} = Samen.Scopes.Identity.Notify.resolve_recipient(Identity.User, ctx.member.credential.id)
    speaks(Identity.User, told, "en_XA")
    text = fn -> Gettext.gettext(Samen.Gettext, "Your email address has been verified.") end
    assert {:ok, notice} = Samen.Scopes.Identity.Notify.notify_credential(Identity.User, ctx.member.credential.id, "email_verified", text)
    assert body(notice) == "[Your email address has been verified.]"
  end

  test "the digest is in the language of the person, with one update and with more", ctx do
    speaks(Identity.User, ctx.member_id, "en_XA")
    for person <- [ctx.member_id, ctx.viewer_id, ctx.viewer_id], do: notice(ctx.org_id, person)
    loader = fn _org_id, id -> {:ok, %{struct: Ash.get!(Identity.User, id, load: [:emails, :handle], authorize?: false), resource: Identity.User}} end
    done = Digest.run(~U[2027-01-04 09:00:00Z], recipient_loader: loader, render_opts: [repo: Repo, name_field: :handle], fallback_adapter: LocalSink, env: :test)
    assert length(for({:sent, _, _, _} = one <- done, do: one)) >= 2

    subjects = Enum.map(LocalSink.messages(), & &1.subject)
    assert "[Your digest: 1 update]" in subjects
    # CONTROL: a colleague, in the same run
    assert "Your digest: 2 updates" in subjects
  end

  test "a digest whose own zone is no zone any more comes at eight on the clock of the person", ctx do
    # 9:30 in Tokyo, half past midnight in UTC
    now = ~U[2027-01-04 00:30:00Z]
    Identity.User |> Ash.get!(ctx.member_id, authorize?: false) |> Ash.Changeset.for_update(:update, %{time_zone: "Asia/Tokyo"}) |> Ash.update!(authorize?: false)
    loader = fn _org_id, id -> {:ok, %{struct: Ash.get!(Identity.User, id, load: [:emails, :handle], authorize?: false), resource: Identity.User}} end

    for {person, zone} <- [{ctx.member_id, "Mars/Base"}, {ctx.viewer_id, "Mars/Base"}] do
      notice(ctx.org_id, person)
      Samen.Scopes.Primitives.NotificationPreference
      |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, recipient_id: person, event_type: "__digest__", digest_timezone: zone})
      |> Ash.create!(authorize?: false)
    end

    done = Digest.run(now, recipient_loader: loader, render_opts: [repo: Repo, name_field: :handle], fallback_adapter: LocalSink, env: :test)
    assert {:sent, ctx.org_id, ctx.member_id, 1} in done
    # CONTROL: a colleague without a zone, for whom it is still night
    assert {:skipped, ctx.org_id, ctx.viewer_id, :not_due} in done
  end

  test "the survey and the line to unsubscribe are in the default of the organization that writes", ctx do
    speaks(Identity.Org, ctx.org_id, "en_XA")
    ticket = Support.Ticket |> Ash.Changeset.for_create(:create, %{subject: "s", status: :open, priority: :normal, org_id: ctx.org_id}) |> Ash.create!(authorize?: false)
    assert {:ok, :sent} = CsatSurvey.send_survey(%{csat_survey_token: Support.CsatSurveyToken}, %{id: ticket.id, org_id: ctx.org_id})
    assert sent().subject == "[How did we do?]"

    assert unsubscribe_line(ctx.org_id) =~ ~r/\AHi\n\n--\n\[Unsubscribe: \S+\]\n\z/
    speaks(Identity.Org, ctx.org_id, nil)
    # CONTROL
    assert unsubscribe_line(ctx.org_id) =~ ~r/\AHi\n\n--\nUnsubscribe: \S+\n\z/
  end

  defp unsubscribe_line(org_id) do
    claims = %{org_id: org_id, kind: :subscriber, person_id: Ash.UUID.generate(), send_id: Ash.UUID.generate()}
    assert {:ok, _} = Samen.Marketing.Email.hand_over_to(Marketing, claims, "a@example.test", %{subject: "S", text_body: "Hi", html_body: nil}, fallback_adapter: LocalSink, env: :test)
    sent().text_body
  end

  test "the app's Identity is found beside its memberships, or is the framework's; without one the default counts, and nothing is reported", ctx do
    speaks(Identity.User, ctx.member_id, "en_XA")
    assert Language.of_recipient(ctx.org_id, ctx.member_id) == "en_XA"

    # an app that names no memberships, or a function, runs the framework's Identity all the same
    configure(ActiveMember, nil)
    assert Language.of_recipient(ctx.org_id, ctx.member_id) == "en_XA"
    configure(ActiveMember, membership: {__MODULE__, :resolve})
    assert Language.of_recipient(ctx.org_id, ctx.member_id) == "en_XA"

    domains = Application.fetch_env!(:samen_core, :host_domains)
    configure(:host_domains, domains -- [Identity])
    assert capture_log(fn -> assert Language.of_recipient(ctx.org_id, ctx.member_id) == "en" end) == ""
  end
end
