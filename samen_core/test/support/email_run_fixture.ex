defmodule SamenCore.Support.EmailRunFixture do
  @moduledoc """
  A workflow about the contacts of `OutreachFixture`, with emails in it, and what it needs to run: the automation fixture, a provider that answers
  what the test says (`AnsweringMailProvider`), the mailbox as the source of replies, and an active owner.
  """
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias Samen.Jobs.Triggers
  alias SamenCore.Support.{AgentMembershipFixture, AnsweringMailProvider, AutomationCorpus, AutomationDrain, AutomationFixture, CrmScopeFixture, MailboxFixture, OutreachFixture}
  alias SamenCore.Support.AutomationFixture.{Run, Transition, Workflow}
  alias SamenCore.TestRepo, as: Repo

  @keys [:delivery_provider, :delivery_env, :host_domains, Samen.Sequences.SendWorker, Samen.Sequences.ReplyCheck, Samen.Sequences.MailboxReplyCheck] ++
          [Samen.Delivery.Chokepoint, Samen.Delivery.AuthMailer, Samen.Marketing.Unsubscribe, Samen.Delivery.Senders]

  def resource_key, do: inspect(CrmScopeFixture.Person)

  @doc "Configure the application, and restore it when the test ends."
  def setup! do
    AutomationCorpus.setup!()
    before = Map.new(@keys, &{&1, Application.fetch_env(:samen_core, &1)})

    on_exit(fn ->
      for {key, value} <- before do
        with :error <- value, do: Application.delete_env(:samen_core, key)
        with {:ok, value} <- value, do: Application.put_env(:samen_core, key, value)
      end
    end)

    for key <- @keys -- [:host_domains], do: Application.delete_env(:samen_core, key)
    configure!()
    start_supervised!(%{id: AnsweringMailProvider, start: {AnsweringMailProvider, :start, []}})
    :ok
  end

  @doc "The environment alone, for a program that is no test."
  def configure! do
    put(:host_domains, Enum.uniq(Application.get_env(:samen_core, :host_domains, []) ++ [OutreachFixture]))
    put(:delivery_env, :prod)
    put(:delivery_provider, {AnsweringMailProvider, %{}})
    put(Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck)
    put(Samen.Sequences.MailboxReplyCheck, message_resource: MailboxFixture.MailMessage)
    put(Samen.Delivery.AuthMailer, base_url: "https://app.example.test")
    put(Samen.Marketing.Unsubscribe, paths: %{OutreachFixture => "/unsubscribe/contact"})
  end

  defp put(key, value), do: Application.put_env(:samen_core, key, value)

  def org!(role \\ :admin) do
    {org, owner} = {Ash.UUID.generate(), Ash.UUID.generate()}
    AgentMembershipFixture.register(owner, org, role)
    %{org: org, owner: owner}
  end

  def scope(ctx, role), do: %Samen.Scope{actor: %{id: Ash.UUID.generate(), org_id: ctx.org, role: role, kind: :tenant, plane: :tenant}}

  def create!(resource, action \\ :create, attrs), do: resource |> Ash.Changeset.for_create(action, attrs, authorize?: false) |> Ash.create!()

  def contact!(ctx, address \\ "ada@example.test"),
    do: create!(CrmScopeFixture.Person, %{org_id: ctx.org, full_name: %{first: "Ada", last: "C"}, emails: if(address, do: [%{label: "work", address: address}], else: [])})

  # ── steps ───────────────────────────────────────────────────────────────────────────────────────────────────────

  def step(key, kind, config, outcomes),
    do: %{"key" => key, "kind" => kind, "title" => nil, "config" => config, "outcomes" => for({k, to} <- outcomes, do: %{"key" => k, "label" => nil, "to" => to})}

  def email(key, to, subject \\ nil),
    do: step(key, "email", %{"subject" => subject || key, "text" => "Text of #{key}"}, [{"sent", to}, {"replied", "end"}, {"refused", "end_failed"}, {"unknown", "ask"}])

  def reply_wait(key, to), do: step(key, "wait", %{"mode" => "event", "event" => "replied", "timeout_minutes" => 60}, [{"done", "end"}, {"timeout", to}])
  def ask(on, again), do: step("ask", "person", %{"role" => "member"}, [{"go_on", on}, {"again", again}])

  @doc "One email, a wait that a reply ends, a second email, and a person for an email of which it is not known whether it arrived."
  def two_emails, do: [email("one", "between"), reply_wait("between", "two"), email("two", "end"), ask("between", "one")]

  def workflow!(ctx, steps \\ two_emails(), attrs \\ %{}) do
    base = %{org_id: ctx.org, owner_id: ctx.owner, name: "Welcome", status: :active, trigger_kind: :manual, resource_key: resource_key(), steps: steps}
    Workflow |> create!(Map.merge(base, attrs)) |> Ash.load!([:org_id], authorize?: false)
  end

  # ── runs ────────────────────────────────────────────────────────────────────────────────────────────────────────

  @doc "Start the workflow for the contact, up to the job of the first email or further."
  def start!(workflow, contact) do
    {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: workflow.org_id, resource_key: workflow.resource_key, record_id: contact.id})
    Oban.drain_queue(queue: :automation)
    until_begun(workflow)
  end

  # One job at a time, so that the job of the email is left. A job of another run may come first.
  defp until_begun(workflow) do
    Oban.drain_queue(queue: :automation_emails, with_limit: 1)

    case runs(workflow) do
      [%{state: :queued}] -> until_begun(workflow)
      [] -> until_begun(workflow)
      [run] -> run
    end
  end

  def runs(%{id: id}), do: Run |> Ash.Query.filter(workflow_id == ^id) |> Ash.Query.ensure_selected([:org_id, :definition]) |> Ash.read!(authorize?: false)
  def run!(workflow), do: workflow |> runs() |> then(fn [run] -> run end)
  def moves(run), do: Transition |> Ash.Query.filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false) |> Enum.map(&{&1.from_step, &1.outcome, &1.to_step})
  def rows(run), do: Repo.all(from(s in OutreachFixture.StepSend, where: s.run_id == ^run.id, order_by: s.visit))
  def states(run), do: Enum.map(rows(run), &{&1.visit, &1.status, &1.reason})
  def sent, do: Enum.map(AnsweringMailProvider.sent(), fn {address, content} -> {address, content.subject} end)

  def due!(run), do: Repo.query!("UPDATE sar_run SET sar_wake_at = $1 WHERE sar_id = $2", [DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second), Ecto.UUID.dump!(run.id)])

  @doc "One minute of the clock: the real scan, the jobs it makes, and what those lead to."
  def minute do
    for %{resource: Run, scheduler: scheduler} <- Triggers.scans([AutomationFixture]), do: :ok = scheduler.perform(%Oban.Job{args: %{}})
    Oban.drain_queue(queue: :automation_timers)
    AutomationDrain.all()
  end

  @doc "The job of an email, performed here."
  def perform(run) do
    row = List.last(rows(run))
    Samen.Automation.EmailWorker.perform(%Oban.Job{args: %{"mount" => "#{OutreachFixture}", "send_id" => row.id, "org_id" => run.org_id}})
  end

  def reply!(ctx, contact, at \\ DateTime.utc_now()) do
    create!(MailboxFixture.MailMessage, %{
      org_id: ctx.org,
      direction: :inbound,
      external_id: "msg-#{Ash.UUID.generate()}",
      subject_key: "crm.person",
      subject_id: contact.id,
      occurred_at: DateTime.truncate(at, :second),
      subject: "Re",
      body: "Yes",
      counterparty_address: "ada@example.test"
    })
  end
end
