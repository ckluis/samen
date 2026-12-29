defmodule Samen.Web.CampaignSendPageTest do
  @moduledoc """
  The page of a campaign that is sent in the background (ADR-014 §7): an admin starts, pauses, continues and cancels it; the page
  shows the numbers of the rows, the reasons, and when a run is stuck; it reads itself again while the campaign is being sent.
  What a run does is proven in samen_core (`test/marketing/campaign_run_test.exs`); here the real jobs only make the rows.
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Samen.VaultTokenAssert

  alias Samen.Marketing.Campaigns
  alias Samen.Web.Marketing.CampaignLive
  alias Samen.Scopes.Marketing.{Campaign, Send, Subscriber, Template}
  alias Samen.WebTest.Repo

  defmodule Provider do
    @moduledoc "Takes every email except one to an address with `refuse` in it, and tells the test."
    use Samen.Delivery.Provider

    @impl true
    def configured?(_config), do: true
    @impl true
    def capabilities, do: [:headers]
    @impl true
    def redact_payload(_payload), do: %{}
    @impl true
    def verify_and_parse_event(_, _, _), do: {:error, :not_implemented}
    @impl true
    def parse_inbound(_, _, _), do: {:error, :not_implemented}

    @impl true
    def deliver(message, config) do
      {:ok, address} = config.resolve_recipient.(message)
      send(config.test, {:mailed, address})
      if address =~ "refuse", do: {:error, :rejected}, else: {:ok, %{provider_message_id: "m-1"}}
    end
  end

  setup do
    seeded = Samen.WebTest.Seeds.seed_all()
    before = for key <- [:delivery_provider, Campaigns, Samen.Delivery.AuthMailer, Samen.Marketing.Unsubscribe], do: {key, Application.fetch_env(:samen_core, key)}

    on_exit(fn ->
      for {key, value} <- before do
        with {:ok, value} <- value, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key))
      end
    end)

    Application.put_env(:samen_core, :delivery_provider, {Provider, %{test: self(), from: "hello@northwind.example"}})
    Application.put_env(:samen_core, Campaigns, per_minute: 60_000)
    Application.put_env(:samen_core, Samen.Delivery.AuthMailer, base_url: "https://app.example.test")
    Application.put_env(:samen_core, Samen.Marketing.Unsubscribe, paths: %{Samen.Scopes.Marketing => "/unsubscribe"})
    m = seeded.marketing

    %{
      org_id: seeded.org_id,
      campaign: m.campaign,
      params: %{"send" => %{"template_id" => m.template.id, "segment_id" => m.segment.id}},
      active: m.active_subscriber,
      page: open(build_mount(:marketing), seeded.org_id, m.campaign.id)
    }
  end

  defp open(mount, org_id, campaign_id, transport \\ nil) do
    %Phoenix.LiveView.Socket{transport_pid: transport}
    |> Phoenix.Component.assign(samen_mount: mount, samen_acting_as: false, org_id: org_id, campaign_id: campaign_id, return_to: nil)
    |> CampaignLive.load(org_id, campaign_id)
  end

  defp event(page, name, params \\ %{}) do
    {:noreply, page} = CampaignLive.handle_event(name, params, page)
    page
  end

  defp again(page) do
    {:noreply, page} = CampaignLive.handle_info(:refresh, page)
    page
  end

  defp html(page), do: render_html(CampaignLive, page.assigns)
  defp run_jobs, do: Oban.drain_queue(queue: :campaigns, with_recursion: true)
  defp subscriber!(org_id, email), do: Subscriber |> Ash.Changeset.for_create(:create, %{org_id: org_id, email: email}, authorize?: false) |> Ash.create!()
  defp set!(campaign, set), do: {1, _} = Repo.update_all(from(c in Campaign, where: c.id == ^campaign.id), set: set)
  defp status(campaign), do: Repo.get!(Campaign, campaign.id).status

  test "starting sends nothing itself; the numbers and the reasons follow the rows", ctx do
    subscriber!(ctx.org_id, "refuse@example.test")
    assert html(ctx.page) =~ "No emails yet."
    page = event(ctx.page, "send_campaign", ctx.params)
    assert page.assigns.notice == "The campaign is being sent. You can leave this page."
    refute_received {:mailed, _}
    assert status(ctx.campaign) == :sending
    out = html(page)
    refute out =~ ~s(id="send-campaign-form")
    assert out =~ "The segment is still being read"
    assert out =~ ~s(phx-click="pause_campaign") and out =~ ~s(phx-click="cancel_campaign")
    refute out =~ ~s(phx-click="continue_campaign")

    run_jobs()
    out = page |> again() |> html()
    assert_received {:mailed, _}
    for text <- ["sent 1", "failed 1", "refused 1", "queued 0", "1 on the suppression list"], do: assert(out =~ text)
    assert out =~ "1 refused by the mail provider or without an answer from it; not repeated"
    refute out =~ ~s(id="campaign-controls")
    refute_vault_token(out)
  end

  test "a start without a template or a segment changes nothing and says so", ctx do
    for missing <- ["template_id", "segment_id"] do
      page = event(ctx.page, "send_campaign", put_in(ctx.params, ["send", missing], ""))
      assert page.assigns.notice == "Choose a template and a segment before sending."
    end

    assert event(ctx.page, "send_campaign").assigns.notice == "Choose a template and a segment before sending."
    assert status(ctx.campaign) == :draft
  end

  test "a template that is switched off is not sent: the start says so, and a campaign under way stops with the reason", ctx do
    switch = fn on -> Template |> Repo.get!(ctx.params["send"]["template_id"]) |> Ash.Changeset.for_update(:update, %{enabled: on}, authorize?: false) |> Ash.update!() end
    switch.(false)
    assert event(ctx.page, "send_campaign", ctx.params).assigns.notice == "This template is switched off."
    assert status(ctx.campaign) == :draft

    # CONTROL, and the switch between the start and the first email
    switch.(true)
    page = event(ctx.page, "send_campaign", ctx.params)
    assert status(ctx.campaign) == :sending
    switch.(false)
    run_jobs()
    refute_received {:mailed, _}
    assert page |> again() |> html() =~ "The campaign stopped: its template is switched off."
  end

  test "while its organization is suspended a campaign waits, and it goes on by itself when the suspension is lifted", ctx do
    suspend = suspension(ctx)
    event(ctx.page, "send_campaign", ctx.params)
    assert {1, _} = suspend.(now())
    run_jobs()
    refute_received {:mailed, _}
    assert status(ctx.campaign) == :sending
    assert [%{state: "scheduled"}] = Repo.all(from(j in Oban.Job, where: j.queue == "campaigns" and j.state not in ["completed", "cancelled"]))

    suspend.(nil)
    Repo.update_all(from(j in Oban.Job, where: j.queue == "campaigns" and j.state == "scheduled"), set: [state: "available", scheduled_at: DateTime.utc_now()])
    run_jobs()
    assert_received {:mailed, _}
    assert status(ctx.campaign) == :sent
  end

  test "an email that is part of no campaign waits as well", ctx do
    suspend = suspension(ctx)
    row = Send |> Ash.Changeset.for_create(:create_checked, %{org_id: ctx.org_id, template_id: ctx.params["send"]["template_id"], subscriber_id: ctx.active.id}, authorize?: false) |> Ash.create!()
    {:ok, job} = Samen.Scopes.Marketing.SendWorker.queue(row, ctx.org_id)
    job = Repo.get!(Oban.Job, job.id)
    suspend.(now())
    assert {:snooze, _} = Samen.Scopes.Marketing.SendWorker.perform(job)
    refute_received {:mailed, _}
    assert Repo.get!(Send, row.id).status == :queued
    suspend.(nil)
    assert :ok = Samen.Scopes.Marketing.SendWorker.perform(job)
    assert_received {:mailed, _}
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  # the organization of the seed as a row, and what sets or lifts its suspension
  defp suspension(ctx) do
    Repo.insert_all(Samen.Scopes.Identity.Org, [%{id: ctx.org_id, name: "Northwind", inserted_at: now(), updated_at: now()}])
    fn at -> Repo.update_all(from(o in Samen.Scopes.Identity.Org, where: o.id == ^ctx.org_id), set: [suspended_at: at]) end
  end

  test "a second start, from a page opened before, is refused with the reason", ctx do
    event(ctx.page, "send_campaign", ctx.params)
    assert event(ctx.page, "send_campaign", ctx.params).assigns.notice == "This campaign is already being sent."
    run_jobs()
    # the other person of the seed is on the suppression list
    assert Repo.aggregate(from(s in Send, where: s.campaign_id == ^ctx.campaign.id and s.status == ^:delivered), :count) == 1
  end

  test "pause, continue and cancel move the campaign and change the controls", ctx do
    page = ctx.page |> event("send_campaign", ctx.params) |> event("pause_campaign")
    assert status(ctx.campaign) == :paused
    out = html(page)
    assert out =~ ~s(phx-click="continue_campaign") and out =~ ~s(phx-click="cancel_campaign")
    refute out =~ ~s(phx-click="pause_campaign")
    run_jobs()
    refute_received {:mailed, _}

    page = event(page, "continue_campaign")
    assert status(ctx.campaign) == :sending
    page = event(page, "cancel_campaign")
    assert status(ctx.campaign) == :cancelled
    refute html(page) =~ ~s(id="campaign-controls")
    run_jobs()
    refute_received {:mailed, _}
    assert event(page, "continue_campaign").assigns.notice == "Only a paused or failed campaign can be continued."
  end

  test "a stuck run says so and can be continued; a waiting one says until when", ctx do
    page = event(ctx.page, "send_campaign", ctx.params)
    refute html(page) =~ ~s(id="campaign-stuck")

    Repo.update_all(from(j in Oban.Job, where: j.queue == "campaigns"), set: [state: "scheduled", scheduled_at: ~U[2099-01-02 03:04:05Z]])
    out = page |> again() |> html()
    assert out =~ "The next email goes after 2099-01-02 03:04 UTC."
    refute out =~ ~s(id="campaign-stuck")

    Repo.delete_all(from(j in Oban.Job, where: j.queue == "campaigns"))
    page = again(page)
    assert html(page) =~ "This run is stuck: the campaign is being sent, but no job is left that would do it."
    page = event(page, "continue_campaign")
    refute html(page) =~ ~s(id="campaign-stuck")

    set!(ctx.campaign, started_at: ~U[2026-01-02 03:04:05Z], updated_at: ~U[2026-01-02 03:04:05Z])
    out = page |> again() |> html()
    assert out =~ "nothing has moved since 2026-01-02 03:04 UTC"
    assert out =~ ~s(phx-click="continue_campaign")
  end

  test "each way to fail has a sentence, and continuing is offered only when something is left", ctx do
    for reason <- Campaigns.failure_reasons() do
      set!(ctx.campaign, status: :failed, failure_reason: reason, audience_read_at: ~U[2026-01-02 03:04:05Z])
      out = ctx.page |> again() |> html()
      sentence = CampaignLive.failure_text(reason)
      assert sentence != CampaignLive.failure_text(nil), "#{reason} has no sentence"
      assert out =~ Plug.HTML.html_escape(sentence)
      # no row is queued: only an empty segment can be read again
      assert out =~ ~s(phx-click="continue_campaign") == (reason == :no_recipients)
    end

    for reason <- Campaigns.send_reasons(), do: refute(CampaignLive.reason_text(reason) == CampaignLive.reason_text(nil), "#{reason} has no text")
  end

  test "an operator sees the numbers and no control, and no event moves the campaign", ctx do
    event(ctx.page, "send_campaign", ctx.params)
    run_jobs()
    set!(ctx.campaign, status: :paused)
    assert html(again(ctx.page)) =~ ~s(id="campaign-controls")

    page = open(build_mount(:marketing, plane: :operator, target_org_id: ctx.org_id), ctx.org_id, ctx.campaign.id)
    out = html(page)
    assert out =~ "sent 1"
    refute out =~ ~s(id="campaign-controls")
    refute out =~ Samen.WebTest.Seeds.active_subscriber_email()
    assert event(page, "continue_campaign").assigns.notice == "Only an admin can send a campaign."
    assert status(ctx.campaign) == :paused
  end

  test "the open page reads itself again while the campaign is being sent, with one timer, and stops after", ctx do
    page = open(build_mount(:marketing), ctx.org_id, ctx.campaign.id, self())
    assert page.assigns.refresh_timer == nil
    page = event(page, "send_campaign", ctx.params)
    first = page.assigns.refresh_timer
    assert Process.read_timer(first) in 1..3_000
    page = again(page)
    refute Process.read_timer(first)
    assert Process.read_timer(page.assigns.refresh_timer)
    run_jobs()
    assert again(page).assigns.refresh_timer == nil
    # the first render of a page is not open yet
    set!(ctx.campaign, status: :sending)
    assert open(build_mount(:marketing), ctx.org_id, ctx.campaign.id).assigns.refresh_timer == nil
  end
end
