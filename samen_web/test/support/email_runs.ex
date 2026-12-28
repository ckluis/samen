defmodule Samen.WebTest.EmailRuns do
  @moduledoc "Workflows that send emails to the contacts of the test host: the wiring of the engine, a provider that records, the steps, and the rows earlier releases left."

  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.Scopes.Outreach

  defmodule Provider do
    @moduledoc "Records each email in the process named after it, and answers what the test said."
    use Samen.Delivery.Provider

    def start, do: Agent.start_link(fn -> {[], :ok} end, name: __MODULE__)
    def answer(answer), do: Agent.update(__MODULE__, fn {sent, _answer} -> {sent, answer} end)
    def sent, do: Agent.get(__MODULE__, fn {sent, _answer} -> Enum.reverse(sent) end)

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
      answer = Agent.get_and_update(__MODULE__, fn {sent, answer} -> {answer, {[{address, config.subject} | sent], answer}} end)
      if answer == :ok, do: {:ok, %{provider_message_id: "msg-#{System.unique_integer([:positive])}"}}, else: answer
    end
  end

  @keys [:host_domains, :delivery_provider, Samen.Sequences.ReplyCheck, Samen.Sequences.MailboxReplyCheck, Samen.Delivery.AuthMailer, Samen.Marketing.Unsubscribe]

  @doc "Wire the engine and the sending until the test ends."
  def wire! do
    before = for key <- @keys, do: {key, Application.fetch_env(:samen_core, key)}

    ExUnit.Callbacks.on_exit(fn ->
      for {key, value} <- before, do: with({:ok, value} <- value, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key)))
    end)

    R.wire!()
    put(:host_domains, Enum.uniq(Application.get_env(:samen_core, :host_domains, []) ++ [Outreach]))
    put(:delivery_provider, {Provider, %{}})
    put(Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck)
    put(Samen.Sequences.MailboxReplyCheck, message_resource: Samen.WebTest.Mailbox.MailMessage)
    put(Samen.Delivery.AuthMailer, base_url: "https://app.example.test")
    put(Samen.Marketing.Unsubscribe, paths: %{Outreach => "/unsubscribe/contact"})
    ExUnit.Callbacks.start_supervised!(%{id: Provider, start: {Provider, :start, []}})
    :ok
  end

  defp put(key, value), do: Application.put_env(:samen_core, key, value)

  def resource_key, do: "Samen.Scopes.Crm.Person"

  @doc "An email, a wait that a reply ends, and a second email."
  def steps do
    [
      email("one", "Hello", "between"),
      %{"key" => "between", "kind" => "wait", "title" => nil, "config" => %{"mode" => "event", "event" => "replied", "timeout_minutes" => 1440}, "outcomes" => [R.out("done", "end"), R.out("timeout", "two")]},
      email("two", "Still there?", "end")
    ]
  end

  defp email(key, subject, to) do
    ways = [R.out("sent", to), R.out("replied", "end"), R.out("refused", "end_failed"), R.out("unknown", "end_failed")]
    %{"key" => key, "kind" => "email", "title" => nil, "config" => %{"subject" => subject, "text" => "Text of #{key}"}, "outcomes" => ways}
  end

  @doc "A workflow with these emails that is open to the members of the organization: its sequence. `attrs` of the workflow override."
  def opened!(org_id, attrs \\ %{}) do
    workflow = R.workflow!(org_id, Ash.UUID.generate(), steps(), Map.merge(%{name: "Onboarding drip", resource_key: resource_key()}, attrs))
    {:ok, sequence} = org_id |> sequence!(workflow.name) |> Samen.Sequences.Door.hand_over(workflow.id)
    sequence
  end

  @doc "A sequence that no workflow sends the emails of."
  def sequence!(org_id, name),
    do: Outreach.Sequence |> Ash.Changeset.for_create(:create, %{org_id: org_id, name: name, status: :active}, authorize?: false) |> Ash.create!()

  @doc "An enrollment as earlier releases stored one. No action makes it, so the row is written as it is."
  def past_enrollment!(org_id, sequence, person_id, attrs \\ %{}) do
    now = DateTime.utc_now()
    row = %Outreach.Enrollment{id: Ash.UUID.generate(), org_id: org_id, sequence_id: sequence.id, person_id: person_id, status: :completed, current_step: 0, enrolled_at: now, inserted_at: DateTime.truncate(now, :second), updated_at: DateTime.truncate(now, :second)}
    row |> struct!(attrs) |> Samen.WebTest.Repo.insert!()
  end

  @doc "An email of such an enrollment."
  def past_send!(enrollment, step_index, status, reason \\ nil) do
    now = DateTime.utc_now(:second)

    Samen.WebTest.Repo.insert!(%Outreach.StepSend{
      id: Ash.UUID.generate(),
      org_id: enrollment.org_id,
      enrollment_id: enrollment.id,
      person_id: enrollment.person_id,
      step_index: step_index,
      status: status,
      reason: reason,
      queued_at: now,
      inserted_at: now,
      updated_at: now
    })
  end
end
