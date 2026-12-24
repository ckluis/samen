defmodule Samen.Marketing.CampaignRunTest do
  @moduledoc """
  A campaign is sent in the background (ADR-014 §7): starting it is one transaction, every person gets at most one email, the
  lists are read when the email is about to go, a pause stops the next one, and a run that cannot send never ends as sent.

  The mail provider is a double that writes down what it was asked to send and answers what the test says. The jobs are the real
  ones, taken from the queue. Two workers at the same time are proven in `campaign_two_workers_test.exs`, on real transactions.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Samen.Marketing.{CampaignRun, Campaigns, CampaignWorker, Mount}
  alias Samen.Scope
  alias SamenCore.Support.SuppressionFixture
  alias SamenCore.Support.SuppressionFixture.{Campaign, Segment, Send, Subscriber, Suppression, Template}
  alias SamenCore.TestRepo, as: Repo

  defmodule Provider do
    @moduledoc "Records each email as `{address, content}` and answers with the function the test set."
    use Samen.Delivery.Provider

    def start, do: Agent.start_link(fn -> %{sent: [], answer: fn _address, _n -> :ok end} end, name: __MODULE__)
    def answer(fun), do: Agent.update(__MODULE__, &%{&1 | answer: fun})
    def sent, do: Agent.get(__MODULE__, &Enum.reverse(&1.sent))
    def addresses, do: Enum.map(sent(), &elem(&1, 0))

    @impl true
    def configured?(config), do: Map.get(config, :configured, true)
    @impl true
    def capabilities, do: []
    @impl true
    def redact_payload(_payload), do: %{}
    @impl true
    def verify_and_parse_event(_, _, _), do: {:error, :not_implemented}
    @impl true
    def parse_inbound(_, _, _), do: {:error, :not_implemented}

    @impl true
    def deliver(message, config) do
      {:ok, address} = config.resolve_recipient.(message)

      {answer, n} =
        Agent.get_and_update(__MODULE__, fn state ->
          sent = [{address, Map.take(config, [:subject, :text_body, :html_body])} | state.sent]
          {{state.answer, length(sent)}, %{state | sent: sent}}
        end)

      # called here, not in the agent: an answer may write to the database, raise or exit
      case answer.(address, n) do
        :ok -> {:ok, %{provider_message_id: "msg-#{n}"}}
        other -> other
      end
    end
  end

  setup do
    Samen.TestSandbox.shared!(Repo)
    start_supervised!(%{id: Provider, start: {Provider, :start, []}})

    keys = [:delivery_provider, :delivery_provider_overrides, :delivery_env, Samen.Scopes.Marketing.SendWorker, Campaigns, Samen.Delivery.Chokepoint]
    before = Map.new(keys, &{&1, Application.fetch_env(:samen_core, &1)})

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    for key <- keys, do: Application.delete_env(:samen_core, key)
    Application.put_env(:samen_core, :delivery_env, :prod)
    Application.put_env(:samen_core, :delivery_provider, {Provider, %{}})
    config(batch_size: 2)

    org = Ash.UUID.generate()
    %{org: org, admin: scope(org, :admin), template: template!(org), segment: segment!(org)}
  end

  defp config(opts), do: Application.put_env(:samen_core, Campaigns, Keyword.merge([per_minute: 60_000], opts))
  defp scope(org, role), do: Scope.new(%{id: Ash.UUID.generate(), org_id: org, role: role})
  defp create!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()

  defp template!(org, attrs \\ %{}),
    do: create!(Template, Map.merge(%{org_id: org, name: "Letter", subject_line: "News", body_html: "<p>Hello <b>you</b></p><p>1 &lt; 2</p>"}, attrs))

  defp segment!(org, status \\ "active"), do: create!(Segment, %{org_id: org, name: "Everybody", filter_criteria: %{"status" => status}})
  defp subscriber!(org, email, attrs \\ %{}), do: create!(Subscriber, Map.merge(%{org_id: org, email: email}, attrs))
  defp campaign!(org), do: create!(Campaign, %{org_id: org, name: "Spring"})

  defp people!(org, n), do: for(i <- 1..n, do: subscriber!(org, "p#{i}@example.test"))

  defp started!(ctx) do
    {:ok, campaign} = Campaigns.start(campaign!(ctx.org), ctx.template.id, ctx.segment.id, scope: ctx.admin)
    campaign
  end

  defp jobs(campaign, states \\ ["available", "scheduled", "retryable", "executing"]) do
    Repo.all(from(j in Oban.Job, where: j.queue == "campaigns" and j.state in ^states and fragment("?->>'campaign_id'", j.args) == ^campaign.id, order_by: j.id))
  end

  # Run every job of the queue, and those they enqueue. A job that waits or failed is left where it is. No campaign of these
  # tests needs a hundred steps; one that does goes round in circles.
  defp run_jobs(round \\ 1) do
    %{success: done} = Oban.drain_queue(queue: :campaigns)
    cond do
      done == 0 -> :ok
      round == 100 -> flunk("the jobs of the campaign do not end")
      true -> run_jobs(round + 1)
    end
  end

  defp stored(campaign), do: Repo.get!(Campaign, campaign.id)
  defp sends(campaign), do: Repo.all(from(s in Send, where: s.campaign_id == ^campaign.id, order_by: s.id))
  defp numbers(campaign), do: campaign |> Campaigns.progress() |> Map.take([:queued, :sending, :sent, :refused, :failed])
  defp refused(result), do: elem(result, 1) |> elem(1)

  describe "starting" do
    test "writes the state, the audit event and one job together, and the job carries names and ids only", ctx do
      people!(ctx.org, 1)
      campaign = started!(ctx)

      assert %{status: :sending, run: 1, template_id: template_id, segment_id: segment_id, started_at: %DateTime{}} = stored(campaign)
      assert {template_id, segment_id} == {ctx.template.id, ctx.segment.id}
      assert [job] = jobs(campaign)

      assert job.args == %{
               "mount" => "Elixir.SamenCore.Support.SuppressionFixture",
               "org_id" => ctx.org,
               "campaign_id" => campaign.id,
               "run" => 1,
               "step" => 0,
               "actor_id" => ctx.admin.actor.id
             }

      event = Repo.one!(from(e in Samen.AuditEvent, where: e.subject_id == ^campaign.id))
      assert {event.detail, event.actor_id, event.correlation_id} == {"marketing.campaign.start_sending run=1", ctx.admin.actor.id, ctx.org}
      # nothing was sent by the call itself
      assert Provider.sent() == [] and sends(campaign) == []
    end

    test "leaves neither when the job cannot be written", ctx do
      campaign = campaign!(ctx.org)
      start = fn -> Campaigns.start(campaign, ctx.template.id, ctx.segment.id, scope: ctx.admin) end
      Repo.query!("ALTER TABLE oban_jobs ADD CONSTRAINT no_campaigns CHECK (queue <> 'campaigns')")
      assert_raise Ash.Error.Unknown, ~r/no_campaigns/, start
      Repo.query!("ALTER TABLE oban_jobs DROP CONSTRAINT no_campaigns")
      assert %{status: :draft, run: 0, template_id: nil} = stored(campaign)
      refute Repo.exists?(from(e in Samen.AuditEvent, where: e.subject_id == ^campaign.id))
      # CONTROL
      assert {:ok, _} = start.()
    end

    test "is an admin's, in the own organization, once", ctx do
      campaign = campaign!(ctx.org)
      start = fn scope -> Campaigns.start(campaign, ctx.template.id, ctx.segment.id, scope: scope) end
      assert {:error, :forbidden} = start.(scope(ctx.org, :member))
      assert {:error, _} = start.(scope(Ash.UUID.generate(), :admin))
      assert stored(campaign).status == :draft
      assert {:ok, _} = start.(ctx.admin)
      # the row the caller holds still says draft; the stored one decides
      assert start.(ctx.admin) |> refused() == "This campaign is already being sent."
      assert [_one] = jobs(campaign)
    end

    test "refuses a template or a segment of another organization, one that is switched off and one without a text", ctx do
      other = Ash.UUID.generate()
      start = fn template, segment -> Campaigns.start(campaign!(ctx.org), template.id, segment.id, scope: ctx.admin) end
      assert start.(template!(other), ctx.segment) |> refused() == "This template was not found."
      assert start.(ctx.template, segment!(other)) |> refused() == "This segment was not found."
      assert start.(template!(ctx.org, %{enabled: false}), ctx.segment) |> refused() == "This template is switched off."
      assert start.(template!(ctx.org, %{body_html: " "}), ctx.segment) |> refused() == "This template has no text."
      # what is no id at all is a mistake of the caller, not a sentence for the person
      assert {:error, %Ash.Error.Invalid{}} = start.(%{id: "no-id"}, ctx.segment)
      assert {:ok, _} = start.(ctx.template, ctx.segment)
    end

    test "no other action takes the state, and nobody takes the bookkeeping", ctx do
      campaign = campaign!(ctx.org)

      for {field, value} <- [status: :sent, sent_at: DateTime.utc_now(), run: 7, failure_reason: :gave_up, audience_read_at: DateTime.utc_now()] do
        changeset = Ash.Changeset.for_update(campaign, :update, %{field => value}, scope: ctx.admin)
        refute changeset.valid?, "#{field} is input of an update"
      end

      assert Ash.Changeset.for_update(campaign, :update, %{name: "Autumn"}, scope: ctx.admin).valid?
    end
  end

  # The table is away while `fun` runs.
  defp without(table, fun) do
    Repo.query!("ALTER TABLE #{table} RENAME TO outage")
    fun.()
  after
    Repo.query!("ALTER TABLE outage RENAME TO #{table}")
  end

  describe "sending" do
    test "sends the template to every subscriber of the segment once, over several jobs, and ends as sent", ctx do
      people!(ctx.org, 5)
      subscriber!(ctx.org, "gone@example.test", %{status: :unsubscribed})
      subscriber!(Ash.UUID.generate(), "foreign@example.test")
      campaign = started!(ctx)
      run_jobs()

      assert Enum.sort(Provider.addresses()) == for(i <- 1..5, do: "p#{i}@example.test")

      assert [{_, content} | _] = Provider.sent()
      assert content == %{subject: "News", html_body: "<p>Hello <b>you</b></p><p>1 &lt; 2</p>", text_body: "Hello you\n1 < 2"}

      assert %{status: :sent, sent_at: %DateTime{}, audience_read_at: %DateTime{}, failure_reason: nil} = stored(campaign)
      assert numbers(campaign) == %{queued: 0, sending: 0, sent: 5, refused: 0, failed: 0}
      # a batch of two is a job: three of the audience, three that send and the end
      assert length(jobs(campaign, ["completed"])) == 7

      for row <- sends(campaign) do
        assert %{status: :delivered, run: 1, sent_at: %DateTime{}, taken_at: %DateTime{}, provider_message_id: "msg-" <> _} = row
        assert row.template_id == ctx.template.id
      end
    end

    test "a template's own plain text is sent as it is", ctx do
      people!(ctx.org, 1)
      started!(%{ctx | template: template!(ctx.org, %{body_text: "Plain & simple", body_html: nil})})
      run_jobs()
      started!(%{ctx | template: template!(ctx.org, %{body_text: "Written", body_html: "<p>Marked up</p>"})})
      run_jobs()
      assert [{_, %{text_body: "Plain & simple", html_body: nil}}, {_, %{text_body: "Written", html_body: "<p>Marked up</p>"}}] = Provider.sent()
    end

    test "the segment's rule is the audience", ctx do
      people!(ctx.org, 1)
      subscriber!(ctx.org, "left@example.test", %{status: :unsubscribed})
      campaign = started!(%{ctx | segment: segment!(ctx.org, "unsubscribed")})
      run_jobs()
      # the rule may name them, and still nobody who left is mailed
      assert Provider.sent() == []
      assert %{status: :failed, failure_reason: :nobody_reached} = stored(campaign)
      assert %{refused: 1, reasons: %{unsubscribed: 1}} = Campaigns.progress(campaign)
      assert for(s <- ["bounced", "complained", "nonsense", nil], do: CampaignRun.audience_status(%{filter_criteria: %{"status" => s}})) == [:bounced, :complained, :active, :active]
      assert CampaignRun.audience_status(%{filter_criteria: nil}) == :active
    end

    test "a job that ran and is run again sends nothing twice and makes no second chain", ctx do
      people!(ctx.org, 5)
      campaign = started!(ctx)
      run_jobs()
      done = jobs(campaign, ["completed"])
      assert length(Provider.sent()) == 5

      # the state of the campaign would stop them all; put it back, so only the rows and the unique job hold
      Repo.update_all(from(c in Campaign, where: c.id == ^campaign.id), set: [status: :sending])
      for job <- done, do: assert(CampaignWorker.perform(job) in [:ok, {:snooze, 60}])
      run_jobs()
      assert length(Provider.sent()) == 5
      assert length(jobs(campaign, ["completed"])) == length(done)
    end

    test "a page of the audience that is read twice adds nobody twice", ctx do
      people!(ctx.org, 3)
      campaign = started!(ctx)
      config(batch_size: 10)
      step(campaign)
      assert length(sends(campaign)) == 3
      Repo.update_all(from(c in Campaign, where: c.id == ^campaign.id), set: [audience_after: nil, audience_read_at: nil])
      step(campaign)
      assert length(sends(campaign)) == 3
    end

    test "a step reads one batch of the segment, and ends when its time is over; the next one goes on where it stopped", ctx do
      people!(ctx.org, 2)
      config(batch_size: 1)
      campaign = started!(ctx)

      # a person, a person, and the empty batch that ends the segment
      for {rows, read?} <- [{1, false}, {2, false}, {2, true}] do
        assert {:next, 0} = step(campaign)
        assert length(sends(campaign)) == rows
        assert (stored(campaign).audience_read_at != nil) == read?
      end

      # no time at all: nothing is sent and nothing is lost
      assert {:next, 4} = step(campaign, %{budget: 0, streak: 4})
      assert Provider.sent() == [] and numbers(campaign).queued == 2
      assert {:next, 0} = step(campaign)
      assert length(Provider.sent()) == 1
    end

    test "the database refuses a second email of a campaign to a person, and takes one without a campaign", ctx do
      [person] = people!(ctx.org, 1)
      campaign = campaign!(ctx.org)
      attrs = %{subscriber_id: person.id, org_id: ctx.org, campaign_id: campaign.id}
      create = fn attrs -> Send |> Ash.Changeset.for_create(:create_checked, attrs, scope: ctx.admin) |> Ash.create() end
      assert {:ok, _} = create.(attrs)
      assert {:error, _} = create.(attrs)
      assert {:ok, _} = create.(Map.delete(attrs, :campaign_id))
      assert {:ok, _} = create.(Map.delete(attrs, :campaign_id))
    end

    test "a row somebody queued by hand for the campaign is left to its own job, and its person gets no second one", ctx do
      [person, _other] = people!(ctx.org, 2)
      campaign = campaign!(ctx.org)
      {:ok, single} = Send |> Ash.Changeset.for_create(:create_checked, %{subscriber_id: person.id, org_id: ctx.org, campaign_id: campaign.id}, scope: ctx.admin) |> Ash.create()
      {:ok, campaign} = Campaigns.start(campaign, ctx.template.id, ctx.segment.id, scope: ctx.admin)
      run_jobs()
      assert Provider.addresses() == ["p2@example.test"]
      assert %{status: :queued, run: nil} = Repo.get!(Send, single.id)
      assert stored(campaign).status == :sent
    end

    test "leaves no more than the configured number in a minute", ctx do
      people!(ctx.org, 3)
      config(batch_size: 10, per_minute: 600)
      started!(ctx)
      {microseconds, _} = :timer.tc(fn -> run_jobs() end)
      assert length(Provider.sent()) == 3
      # 600 a minute is one every 100 ms
      assert microseconds >= 300_000

      # a person who is not mailed takes no share of the minute: one email of a second, not four
      for person <- people!(ctx.org, 3), do: create!(Suppression, %{org_id: ctx.org, subscriber_id: person.id, reason: :admin_added})
      one = subscriber!(ctx.org, "one@example.test")
      Repo.update_all(from(s in Subscriber, where: s.org_id == ^ctx.org and s.id not in ^[one.id | listed(ctx.org)]), set: [status: :bounced])
      config(batch_size: 10, per_minute: 60)
      campaign = started!(ctx)
      {microseconds, _} = :timer.tc(fn -> run_jobs() end)
      assert %{sent: 1, refused: 3} = Campaigns.progress(campaign)
      assert microseconds in 1_000_000..2_900_000
    end
  end

  defp listed(org), do: Repo.all(from(l in Suppression, where: l.org_id == ^org, select: l.subscriber_id))

  # One step of the campaign's current run, as its job would run it.
  defp step(campaign, over \\ %{}) do
    {:ok, mount} = Mount.fetch(SuppressionFixture)
    CampaignRun.step(Map.merge(%{mount: mount, org_id: stored(campaign).org_id, campaign_id: campaign.id, run: stored(campaign).run, streak: 0, last?: false}, over))
  end

  describe "a worker that dies" do
    test "after the provider was called: the email is not sent again, and it counts as interrupted", ctx do
      people!(ctx.org, 3)
      config(batch_size: 10)
      campaign = started!(ctx)
      assert {:next, 0} = step(campaign)

      # the process ends inside the second call, so nothing after it is written
      Provider.answer(fn _address, n -> if n == 2, do: exit(:killed), else: :ok end)
      assert catch_exit(step(campaign)) == :killed
      assert numbers(campaign) == %{queued: 1, sending: 1, sent: 1, refused: 0, failed: 0}

      # the job is run again: the third person is mailed, the second is waited for
      assert {:next, 0} = step(campaign)
      assert {:snooze, 60} = step(campaign)
      assert length(Provider.sent()) == 3 and length(Enum.uniq(Provider.addresses())) == 3

      # after ten minutes it counts as lost, and not a second before
      taken_at = ~U[2026-01-02 03:00:00Z]
      Repo.update_all(from(s in Send, where: s.status == ^:sending), set: [taken_at: taken_at])
      assert %{sending: 1, failed: 0, reasons: reasons} = Campaigns.progress(campaign, now: DateTime.add(taken_at, 600))
      assert reasons == %{}
      assert {:snooze, 60} = step(campaign, %{now: DateTime.add(taken_at, 600)})
      assert %{sending: 0, failed: 1, reasons: %{interrupted: 1}} = Campaigns.progress(campaign, now: DateTime.add(taken_at, 601))
      assert :ok = step(campaign, %{now: DateTime.add(taken_at, 601)})
      assert stored(campaign).status == :sent
      assert numbers(campaign) == %{queued: 0, sending: 0, sent: 2, refused: 0, failed: 1}
      assert length(Provider.sent()) == 3
    end

    test "between two jobs: the same job goes on with what is queued", ctx do
      people!(ctx.org, 4)
      campaign = started!(ctx)
      [job] = jobs(campaign)
      assert :ok = CampaignWorker.perform(job)
      # the job that follows is lost together with its node; the one before is run again and enqueues it once more
      Repo.delete_all(from(j in Oban.Job, where: j.id != ^job.id and j.queue == "campaigns"))
      assert Provider.sent() == []
      run_jobs()
      assert length(Provider.sent()) == 4
      assert stored(campaign).status == :sent
    end

    test "a raising provider is a failed email, not a second one", ctx do
      people!(ctx.org, 2)
      Provider.answer(fn _address, n -> if n == 1, do: raise("secret p1@example.test"), else: :ok end)
      campaign = started!(ctx)
      log = capture_log(fn -> run_jobs() end)
      assert length(Provider.sent()) == 2
      assert %{sent: 1, failed: 1, reasons: %{provider_error: 1}} = Campaigns.progress(campaign)
      assert log =~ "marketing_campaign_deliver"
      refute log =~ "secret"
      refute log =~ "example.test"
    end
  end

  describe "who may be mailed is decided when the email is about to go" do
    # Every way out, taken after the campaign was started and its audience read.
    for {name, reason} <- [
          {"the suppression list", :suppression_list},
          {"an unsubscribe", :unsubscribed},
          {"a bounce", :bounced},
          {"a complaint", :complained},
          {"a withdrawn consent", :consent_withdrawn},
          {"the archive", :subscriber_removed},
          {"an erasure", :no_address},
          {"the list of the delivery layer", :kernel}
        ] do
      test "#{name} stops the email of that person and no other", ctx do
        [first, _second] = people!(ctx.org, 2)
        config(batch_size: 10)
        campaign = started!(ctx)
        assert {:next, 0} = step(campaign)
        assert numbers(campaign).queued == 2

        leave(unquote(reason), first, ctx)
        assert {:next, 0} = step(campaign)
        assert Provider.addresses() == ["p2@example.test"]

        expected = if unquote(reason) == :kernel, do: :suppression_list, else: unquote(reason)
        assert %{sent: 1, refused: 1, reasons: reasons} = Campaigns.progress(campaign)
        assert reasons == %{expected => 1}
        assert :ok = step(campaign)
        assert stored(campaign).status == :sent
      end
    end

    test "an entry of the list that is not active, or of another person, stops nothing", ctx do
      [first, _] = people!(ctx.org, 2)
      create!(Suppression, %{org_id: ctx.org, subscriber_id: first.id, reason: :unsubscribed, active: false})
      other = Ash.UUID.generate()
      create!(Suppression, %{org_id: other, subscriber_id: subscriber!(other, "x@example.test").id, reason: :unsubscribed})
      started!(ctx)
      run_jobs()
      assert length(Provider.sent()) == 2
    end

    test "an unreadable list or ledger mails nobody, and the email stays queued", ctx do
      people!(ctx.org, 1)
      config(batch_size: 10)
      campaign = started!(ctx)
      step(campaign)

      for table <- ["sxv_consent_event", "sxp_suppression"] do
        log = capture_log(fn -> assert {:error, :step_failed} = without(table, fn -> step(campaign) end) end)

        assert log =~ "marketing_campaign_step"
        assert Provider.sent() == []
        assert numbers(campaign).queued == 1
      end

      # CONTROL
      step(campaign)
      assert length(Provider.sent()) == 1
    end

    test "a check of the delivery layer that raises mails nobody, and the email stays queued", ctx do
      people!(ctx.org, 1)
      config(batch_size: 10)
      campaign = started!(ctx)
      step(campaign)
      Application.put_env(:samen_core, Samen.Delivery.Chokepoint, suppression_module: Samen.Delivery.SuppressionCheck)
      Application.delete_env(:samen_core, Samen.Delivery.SuppressionCheck)
      capture_log(fn -> assert {:error, :step_failed} = step(campaign) end)
      assert Provider.sent() == [] and numbers(campaign).queued == 1
      Application.delete_env(:samen_core, Samen.Delivery.Chokepoint)
      step(campaign)
      assert length(Provider.sent()) == 1
    end
  end

  defp leave(:suppression_list, person, ctx), do: create!(Suppression, %{org_id: ctx.org, subscriber_id: person.id, reason: :admin_added})
  defp leave(status, person, _ctx) when status in [:unsubscribed, :bounced, :complained], do: update!(person, %{status: status})
  defp leave(:subscriber_removed, person, _ctx), do: Ash.destroy!(person, authorize?: false)
  defp leave(:no_address, person, _ctx), do: {:ok, _} = Samen.Erasure.shred(person.id, repo: Repo)

  defp leave(:consent_withdrawn, person, ctx) do
    SuppressionFixture.ConsentEvent
    |> Ash.Changeset.for_create(:append, %{org_id: ctx.org, subscriber_id: person.id, event: :withdrawn, occurred_at: DateTime.utc_now()}, authorize?: false)
    |> Ash.create!()
  end

  defp leave(:kernel, person, ctx) do
    Application.put_env(:samen_core, Samen.Delivery.Chokepoint, suppression_module: Samen.Delivery.SuppressionCheck)
    before = Application.get_env(:samen_core, Samen.Delivery.SuppressionCheck)
    Application.put_env(:samen_core, Samen.Delivery.SuppressionCheck, repo: Repo)
    on_exit(fn -> if before, do: Application.put_env(:samen_core, Samen.Delivery.SuppressionCheck, before), else: Application.delete_env(:samen_core, Samen.Delivery.SuppressionCheck) end)
    {:ok, _} = Samen.Delivery.Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: person.id, reason: "manual"})
  end

  defp update!(row, attrs), do: row |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()

  # A person presses a button while the provider has an email; the provider takes the email.
  defp pressed({:ok, _campaign}), do: :ok

  describe "pause, continue, cancel" do
    test "a pause comes before the next email, and continuing sends the rest once", ctx do
      people!(ctx.org, 4)
      config(batch_size: 10)
      campaign = started!(ctx)
      step(campaign)
      Provider.answer(fn _address, n -> if n == 2, do: pressed(Campaigns.pause(campaign, scope: ctx.admin)), else: :ok end)
      assert :ok = step(campaign)
      assert length(Provider.sent()) == 2
      assert stored(campaign).status == :paused
      # the email that was with the provider is counted as what it was
      assert numbers(campaign) == %{queued: 2, sending: 0, sent: 2, refused: 0, failed: 0}
      run_jobs()
      assert length(Provider.sent()) == 2

      assert {:ok, %{status: :sending, run: 2}} = Campaigns.continue(campaign, scope: ctx.admin)
      run_jobs()
      assert length(Enum.uniq(Provider.addresses())) == 4 and length(Provider.sent()) == 4
      assert stored(campaign).status == :sent
    end

    test "the job of an earlier run stops when the campaign was continued", ctx do
      people!(ctx.org, 2)
      campaign = started!(ctx)
      {:ok, _} = Campaigns.pause(campaign, scope: ctx.admin)
      {:ok, _} = Campaigns.continue(campaign, scope: ctx.admin)
      [old, new] = jobs(campaign)
      assert {old.args["run"], new.args["run"]} == {1, 2}
      assert :ok = CampaignWorker.perform(old)
      assert sends(campaign) == [] and length(jobs(campaign)) == 2
      assert :ok = CampaignWorker.perform(new)
      assert length(jobs(campaign)) == 3
    end

    test "a cancel is for good, and what was queued is not sent", ctx do
      people!(ctx.org, 3)
      config(batch_size: 10)
      campaign = started!(ctx)
      step(campaign)
      Provider.answer(fn _address, _n -> pressed(Campaigns.cancel(campaign, scope: ctx.admin)) end)
      assert :ok = step(campaign)
      assert length(Provider.sent()) == 1
      assert stored(campaign).status == :cancelled
      assert Campaigns.continue(campaign, scope: ctx.admin) |> refused() == "Only a paused or failed campaign can be continued."
      assert Campaigns.start(campaign, ctx.template.id, ctx.segment.id, scope: ctx.admin) |> refused() == "This campaign was cancelled."
      refute Campaigns.progress(campaign).continuable
    end

    test "each move starts from its own states", ctx do
      moves = %{
        start: &Campaigns.start(&1, ctx.template.id, ctx.segment.id, scope: ctx.admin),
        pause: &Campaigns.pause(&1, scope: ctx.admin),
        continue: &Campaigns.continue(&1, scope: ctx.admin),
        cancel: &Campaigns.cancel(&1, scope: ctx.admin)
      }

      allowed = %{
        draft: [:cancel, :start],
        scheduled: [:cancel, :start],
        sending: [:cancel, :continue, :pause],
        paused: [:cancel, :continue],
        failed: [:cancel, :continue],
        sent: [],
        cancelled: []
      }

      for {status, names} <- allowed do
        ok =
          for {name, move} <- moves do
            campaign = campaign!(ctx.org)
            Repo.update_all(from(c in Campaign, where: c.id == ^campaign.id), set: [status: status])

            case move.(campaign) do
              {:ok, _} -> name
              {:error, {:refused, sentence}} -> assert(is_binary(sentence)) && nil
            end
          end

        assert Enum.reject(ok, &is_nil/1) |> Enum.sort() == names, "from #{status}"
      end
    end

    test "a campaign in the archive sends no further email", ctx do
      people!(ctx.org, 2)
      config(batch_size: 10)
      campaign = started!(ctx)
      step(campaign)
      Provider.answer(fn _address, _n -> :ok = Ash.destroy(stored(campaign), scope: ctx.admin) end)
      assert :ok = step(campaign)
      assert length(Provider.sent()) == 1
    end
  end

  describe "a run that cannot send" do
    test "without a mail provider it ends as failed with the reason, never as sent, and goes on once there is one", ctx do
      people!(ctx.org, 2)

      for unconfigured <- [nil, {Provider, %{configured: false}}] do
        Application.put_env(:samen_core, :delivery_provider, unconfigured)
        campaign = started!(ctx)
        run_jobs()
        assert %{status: :failed, failure_reason: :mail_not_configured, sent_at: nil} = stored(campaign)
        assert Provider.sent() == []
        assert Campaigns.progress(campaign).continuable
      end

      [campaign | _] = Repo.all(from(c in Campaign, where: c.org_id == ^ctx.org))
      Application.put_env(:samen_core, :delivery_provider, {Provider, %{}})
      {:ok, _} = Campaigns.continue(campaign, scope: ctx.admin)
      run_jobs()
      assert %{status: :sent, failure_reason: nil} = stored(campaign)
      assert length(Provider.sent()) == 2
    end

    test "a provider that loses its configuration half way puts the email back and stops", ctx do
      people!(ctx.org, 3)
      config(batch_size: 10)
      campaign = started!(ctx)
      Provider.answer(fn _address, n -> if n == 2, do: {:error, :not_configured}, else: :ok end)
      run_jobs()
      assert %{status: :failed, failure_reason: :mail_not_configured} = stored(campaign)
      assert numbers(campaign) == %{queued: 2, sending: 0, sent: 1, refused: 0, failed: 0}
      event = Repo.one!(from(e in Samen.AuditEvent, where: e.subject_id == ^campaign.id and like(e.detail, "marketing.campaign.failed%")))
      assert event.detail == "marketing.campaign.failed run=1 reason=mail_not_configured"
    end

    test "a provider that asks to wait gets the time it asks for, and the email is sent once", ctx do
      people!(ctx.org, 1)
      campaign = started!(ctx)
      Provider.answer(fn _address, n -> if n == 1, do: {:error, {:throttled, 120}}, else: :ok end)
      run_jobs()
      assert numbers(campaign) == %{queued: 1, sending: 0, sent: 0, refused: 0, failed: 0}
      assert [%{state: "scheduled"}] = jobs(campaign)
      assert %{stuck: nil, waiting_until: %DateTime{} = at} = Campaigns.progress(campaign)
      assert DateTime.diff(at, DateTime.utc_now()) in 100..121
      Oban.drain_queue(queue: :campaigns, with_recursion: true, with_scheduled: true)
      assert stored(campaign).status == :sent
      assert numbers(campaign).sent == 1
    end

    test "an email the provider refuses is failed and not repeated", ctx do
      people!(ctx.org, 3)
      campaign = started!(ctx)
      Provider.answer(fn address, _n -> if address == "p2@example.test", do: {:error, :timeout}, else: :ok end)
      run_jobs()
      assert length(Provider.sent()) == 3
      assert %{sent: 2, failed: 1, reasons: %{provider_error: 1}, continuable: false} = Campaigns.progress(campaign)
      assert stored(campaign).status == :sent
    end

    test "ten failures in a row stop it, over several jobs; nine and a success do not", ctx do
      people!(ctx.org, 12)
      campaign = started!(ctx)
      Provider.answer(fn _address, _n -> {:error, :down} end)
      run_jobs()
      assert length(Provider.sent()) == 10
      assert %{status: :failed, failure_reason: :provider_failing} = stored(campaign)
      assert %{queued: 2, failed: 10, continuable: true} = Campaigns.progress(campaign)

      second = started!(ctx)
      Provider.answer(fn _address, n -> if rem(n - 10, 10) == 0, do: :ok, else: {:error, :down} end)
      run_jobs()
      assert length(Provider.sent()) == 22
      assert stored(second).status == :sent
    end

    test "nobody reached, and nobody there, are failures; a segment that has people since can be continued", ctx do
      campaign = started!(ctx)
      run_jobs()
      assert %{status: :failed, failure_reason: :no_recipients, sent_at: nil} = stored(campaign)
      assert Campaigns.progress(campaign).continuable

      [person] = people!(ctx.org, 1)
      {:ok, _} = Campaigns.continue(campaign, scope: ctx.admin)
      run_jobs()
      assert stored(campaign).status == :sent

      create!(Suppression, %{org_id: ctx.org, subscriber_id: person.id, reason: :admin_added})
      second = started!(ctx)
      run_jobs()
      assert %{status: :failed, failure_reason: :nobody_reached} = stored(second)
      refute Campaigns.progress(second).continuable
    end

    test "a campaign that stops takes no other one of the organization with it", ctx do
      people!(ctx.org, 1)
      [first, second] = for _ <- 1..2, do: started!(ctx)
      Ash.destroy!(ctx.template, authorize?: false)
      assert :ok = step(first)
      assert %{status: :failed, failure_reason: :template_missing} = stored(first)
      assert %{status: :sending, failure_reason: nil} = stored(second)
      assert Repo.aggregate(from(e in Samen.AuditEvent, where: e.correlation_id == ^ctx.org and like(e.detail, "marketing.campaign.failed%")), :count) == 1
    end

    test "a template or a segment that is gone stops it with the reason", ctx do
      people!(ctx.org, 1)
      campaign = started!(ctx)
      Ash.destroy!(ctx.template, authorize?: false)
      run_jobs()
      assert stored(campaign).failure_reason == :template_missing

      ctx = %{ctx | template: template!(ctx.org)}
      campaign = started!(ctx)
      Ash.destroy!(ctx.segment, authorize?: false)
      run_jobs()
      assert stored(campaign).failure_reason == :segment_missing
      assert Provider.sent() == []
    end

    test "an address that cannot be read is tried again, and fails alone in the end", ctx do
      [first, _] = people!(ctx.org, 2)
      config(batch_size: 10)
      campaign = started!(ctx)
      step(campaign)
      # its row says the value is there, and the value is not one the key opens
      Repo.query!("UPDATE pii_vault SET ciphertext = '\\x00'::bytea WHERE subject_id = $1", [first.id])

      capture_log(fn ->
        assert {:next, _} = step(campaign)
        assert Provider.addresses() == ["p2@example.test"]
        assert numbers(campaign).queued == 1
        assert {:error, :address_unreadable} = step(campaign)
        assert numbers(campaign).queued == 1
        assert {:next, 1} = step(campaign, %{last?: true})
      end)

      assert %{failed: 1, reasons: %{address_unreadable: 1}} = Campaigns.progress(campaign)
      assert :ok = step(campaign)
      assert stored(campaign).status == :sent
    end

    test "a step that keeps failing ends the campaign at its last attempt and not before", ctx do
      people!(ctx.org, 1)
      campaign = started!(ctx)
      Application.put_env(:samen_core, :delivery_provider, {NoSuchProvider, %{}})
      [job] = jobs(campaign)
      capture_log(fn -> assert {:error, :step_failed} = CampaignWorker.perform(%{job | attempt: 9}) end)
      assert stored(campaign).status == :sending
      capture_log(fn -> assert {:error, :step_failed} = CampaignWorker.perform(%{job | attempt: 10}) end)
      assert %{status: :failed, failure_reason: :gave_up} = stored(campaign)
    end
  end

  describe "progress" do
    test "says when a run is stuck: no job is left, or nothing moved for ten minutes", ctx do
      people!(ctx.org, 1)
      campaign = started!(ctx)
      now = DateTime.utc_now()
      assert %{stuck: nil} = Campaigns.progress(campaign, now: now)
      assert %{stuck: nil, moved_at: %DateTime{} = moved_at} = Campaigns.progress(campaign, now: DateTime.add(now, 590))
      assert %{stuck: nil} = Campaigns.progress(campaign, now: DateTime.add(moved_at, 600))
      assert %{stuck: :no_progress} = Campaigns.progress(campaign, now: DateTime.add(moved_at, 601))
      # a job that gave up is no job
      Repo.update_all(from(j in Oban.Job, where: j.queue == "campaigns"), set: [state: "discarded"])
      assert %{stuck: :no_job, continuable: true} = Campaigns.progress(campaign, now: now)
      {:ok, _} = Campaigns.continue(campaign, scope: ctx.admin)
      assert %{stuck: nil} = Campaigns.progress(campaign, now: now)
      run_jobs()
      assert %{stuck: nil} = Campaigns.progress(campaign, now: DateTime.add(now, 6000))
    end

    test "counts the rows of this campaign alone", ctx do
      people!(ctx.org, 2)
      first = started!(ctx)
      run_jobs()
      second = campaign!(ctx.org)
      assert numbers(first).sent == 2
      assert numbers(second) == %{queued: 0, sending: 0, sent: 0, refused: 0, failed: 0}
      refute Campaigns.progress(second).continuable
    end
  end

  describe "the name of the mount and the configuration" do
    test "a name that is no Marketing domain is refused", ctx do
      assert {:ok, %{send: Send, repo: Repo, domain: SuppressionFixture} = mount} = Mount.fetch(SuppressionFixture)
      assert {:ok, ^mount} = mount |> Mount.name() |> Mount.fetch()
      for name <- ["Elixir.System", "Elixir.No.Such.Module.Here", System, nil, 7], do: assert({:error, :unknown_mount} = Mount.fetch(name))

      [job] = ctx |> started!() |> jobs()
      assert {:error, :unknown_mount} = CampaignWorker.perform(%{job | args: %{job.args | "mount" => "Elixir.System"}})
    end

    test "a job that names another organization finds no campaign", ctx do
      people!(ctx.org, 1)
      campaign = started!(ctx)
      assert :ok = step(campaign, %{org_id: Ash.UUID.generate()})
      assert sends(campaign) == []
    end

    test "a batch size or a rate that is no whole number within its limits raises" do
      Application.delete_env(:samen_core, Campaigns)
      assert Campaigns.config!() == %{batch_size: 100, per_minute: 600}

      for {key, bad} <- [batch_size: 0, batch_size: 10_001, batch_size: "5", per_minute: 0, per_minute: 60_001, per_minute: 1.5] do
        Application.put_env(:samen_core, Campaigns, [{key, bad}])
        assert_raise ArgumentError, ~r/#{key}: must be a whole number from 1/, &Campaigns.config!/0
      end

      for {key, good} <- [batch_size: 1, batch_size: 10_000, per_minute: 1, per_minute: 60_000] do
        Application.put_env(:samen_core, Campaigns, [{key, good}])
        assert Campaigns.config!()[key] == good
      end
    end
  end
end
