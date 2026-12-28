defmodule SamenCore.Support.AutomationCorpus.Trace do
  @moduledoc "What the corpus's own actions and its mail adapter did, in order. Name-registered: an engine may run them in another process."
  use Samen.Delivery.Provider
  use Agent

  def start_link(_opts \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)
  def add(entry), do: Agent.update(__MODULE__, &[entry | &1])
  def all, do: __MODULE__ |> Agent.get(& &1) |> Enum.reverse()

  @impl true
  def configured?(_config), do: true

  @impl true
  def deliver(message, _config) do
    add({:email, message.send_id, message.to_subscriber_id})
    {:ok, %{provider_message_id: "provider-message"}}
  end

  @doc "The `Samen.Delivery.Chokepoint` suppression contract: everybody is suppressed."
  def suppressed?(_org_id, _subscriber_id), do: true
end

defmodule SamenCore.Support.AutomationCorpus.Probe do
  @moduledoc """
  A host action that records its run and its undo, and answers what its config says: `"answer"` is `ok` (default),
  `error`, `unlisted_error`, `term_error` or `raise`; `"undo"` is `ok` (default), `error` or `raise`.
  """
  @behaviour Samen.Automation.Action

  alias SamenCore.Support.AutomationCorpus.Trace

  @impl true
  def kind, do: :corpus_probe

  @impl true
  def validate(config, _resource_key), do: {:ok, config}

  @impl true
  def run(config, ctx) do
    Trace.add({:run, config["name"], ctx.action_index})

    case config["answer"] || "ok" do
      "ok" -> {:ok, %{kind: :corpus_probe, name: config["name"], nested: %{"dropped" => true}, pair: {1, 2}, detail: "dropped"}}
      "error" -> {:error, :write_failed}
      "unlisted_error" -> {:error, :host_said_no}
      "term_error" -> {:error, {:rejected, "jane@example.test"}}
      "raise" -> raise "jane@example.test"
    end
  end

  @impl true
  def undo(config, meta, _ctx) do
    Trace.add({:undo, config["name"], meta[:name]})

    case config["undo"] || "ok" do
      "ok" -> :ok
      "error" -> {:error, :undo_failed}
      "raise" -> raise "jane@example.test"
    end
  end
end

defmodule SamenCore.Support.AutomationCorpus do
  @moduledoc """
  The recorded behaviour of the automation engine for flat workflows: a list of actions, no waits and no branches.

  Each case is a workflow, the deliveries of its events, and `expect`: what the engine is recorded to do. `observe/2`
  runs a case and answers the same shape, so an engine conforms when the two are equal for every case. The engine is a
  function, so a second implementation is judged by the same recording:

      AutomationCorpus.observe(case, fn workflow, args, attempt -> ... end)

  It gets the stored workflow, the job arguments of `Samen.Automation.StepWorker` (with the pinned definition) and the
  attempt number, and brings the event to its end before it answers. `step_worker/3` and `queued_before/3` are the two ways
  into the engine.

  An observation holds, for each part the engine touches:

    * `results` - what each delivery answered.
    * `runs` - state, error kind and stored outcome list of every run, by event.
    * `trace` - runs and undos of the corpus's own actions, in order, and each email with its `send_id`.
    * `webhooks` - delivery id, event, subject reference and data of every request.
    * `notified` - the number of notifications.
    * `records` - the records after the run; `reminders` and `escalations` - their states.
    * `dispatched` - event, depth and chain of every follow-up event the run's writes put in the queue.
    * `log` - the warning and error lines.
    * `workflow` - the operator's stop reason; `audit` - the audit details written about the workflow.

  All ids are fixed, so delivery ids are literal. An id the database makes is `"<id>"`, a duration `"<ms>"`.

  `setup!/0` configures the application and must run inside a test (it registers its own restore).
  """
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  require Ash.Query
  require Ecto.Query

  alias Samen.Automation.{Advance, Definition, RunRecord, Steps, StepWorker}
  alias Samen.Automation.Actions.{SendEmail, Webhook, WebhookHttpAdapter}
  alias SamenCore.Support.AgentMembershipFixture
  alias SamenCore.Support.AutomationCorpus.{Probe, Trace}
  alias SamenCore.Support.AutomationFixture.{Escalation, Reminder, Run, Target, Transition, Workflow}
  alias SamenCore.Support.NotificationFixture.{Notification, NotificationPreference}
  alias SamenCore.Support.AutomationReleaseBefore
  alias SamenCore.TestRepo

  @org "0c000000-0000-4000-8000-000000000001"
  @owner "0c000000-0000-4000-8000-000000000002"
  @workflow "0c000000-0000-4000-8000-000000000003"
  @target "0c000000-0000-4000-8000-000000000004"
  @fixed [@org, @owner, @workflow, @target]
  @target_key "SamenCore.Support.AutomationFixture.Target"

  @quiet %{
    results: [:ok],
    trace: [],
    webhooks: [],
    notified: 0,
    records: [%{title: "subject", priority: :high, tags: [], owner_id: nil}],
    reminders: [],
    escalations: [],
    dispatched: [],
    log: [],
    workflow: nil,
    audit: []
  }

  @type engine :: (workflow :: map(), args :: map(), attempt :: pos_integer() -> term())

  @doc "The engine, on the job this release starts a run with, performed in this process."
  @spec step_worker(map(), map(), pos_integer()) :: term()
  def step_worker(_workflow, args, attempt), do: StepWorker.perform(%Oban.Job{args: args, attempt: attempt, max_attempts: 3})

  @doc "The same engine, on a job that an earlier release pinned: the definition is its list of actions."
  @spec pinned_before(map(), map(), pos_integer()) :: term()
  def pinned_before(workflow, args, attempt),
    do: StepWorker.perform(%Oban.Job{args: AutomationReleaseBefore.put_pin(args, workflow), attempt: attempt, max_attempts: 3})

  @doc "The recorded cases. `expect` is complete: a part a case does not mention is recorded as untouched."
  @spec cases() :: [map()]
  def cases do
    for c <- SamenCore.Support.AutomationCorpus.Cases.all() do
      Map.merge(
        %{conditions: [], workflow: %{}, deliveries: [%{}], email: :sent, webhook: {:ok, 200}, limit: 60, expect: %{}},
        %{c | expect: Map.merge(@quiet, c.expect)}
      )
    end
  end

  @doc "Configure the application for the corpus and restore it when the test ends."
  def setup! do
    prev_membership = AgentMembershipFixture.install!()
    AgentMembershipFixture.reset()
    AgentMembershipFixture.register(@owner, @org, :admin)

    config = [
      {Samen.Automation, workflow_module: Workflow, run_module: Run, transition_module: Transition, repo: TestRepo},
      {Samen.Automation.Remind, reminder_module: Reminder, repo: TestRepo},
      {Samen.Automation.Escalate, escalation_module: Escalation, repo: TestRepo},
      {Samen.Automation.Action, extra: %{"corpus_probe" => Probe}},
      {Samen.Notifications.Engine, notification_module: Notification, preference_module: NotificationPreference, repo: TestRepo},
      {SendEmail, adapter: Trace, adapter_config: %{}},
      {Webhook, http_adapter: WebhookHttpAdapter.Test, resolver: Webhook.Resolver.Test, resolver_map: %{"hooks.example.test" => {93, 184, 216, 34}}}
    ]

    touched = Keyword.keys(config) ++ [Samen.Delivery.Chokepoint, :automation_rate_limit]
    prev = Map.new(touched, &{&1, Application.fetch_env(:samen_core, &1)})
    for {key, value} <- config, do: Application.put_env(:samen_core, key, value)

    on_exit(fn ->
      AgentMembershipFixture.restore!(prev_membership)
      AgentMembershipFixture.reset()

      for {key, value} <- prev do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    start_supervised!(Trace)
    start_supervised!(WebhookHttpAdapter.Test)
    :ok
  end

  @doc "What an attempt that was cut off leaves: the recorded `run` is at its first step, with a lease of `seconds`."
  @spec started!(struct(), integer()) :: struct()
  def started!(run, seconds \\ 60) do
    lease = DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
    {:ok, running} = Advance.take(run, 0, Advance.start(), :engine, next_job: fn _ -> nil end, waits: %{lease_until: lease})
    running
  end

  @doc "Run `corpus_case` on `engine` and answer what it did, in the shape of the case's `expect`."
  @spec observe(map(), engine()) :: map()
  def observe(corpus_case, engine) do
    if corpus_case.email == :suppressed, do: Application.put_env(:samen_core, Samen.Delivery.Chokepoint, suppression_module: Trace)
    Application.put_env(:samen_core, :automation_rate_limit, corpus_case.limit)
    WebhookHttpAdapter.Test.set_response(corpus_case.webhook)

    target!()
    workflow = workflow!(corpus_case)
    formatter = Logger.Formatter.new(format: "$level $message\n", colors: [enabled: false])

    {results, log} =
      ExUnit.CaptureLog.with_log([level: :warning, formatter: formatter], fn ->
        for {delivery, i} <- Enum.with_index(corpus_case.deliveries, 1) do
          args = args(workflow, delivery, i)
          if delivery[:started], do: started!(RunRecord.open!(workflow, args))
          engine.(Map.put(corpus_case, :resource_key, workflow.resource_key), args, delivery[:attempt] || 1)
        end
      end)

    %{
      results: results,
      runs: runs(),
      trace: Trace.all(),
      webhooks: webhooks(),
      notified: count(Notification),
      records: records(),
      reminders: states(Reminder),
      escalations: states(Escalation),
      dispatched: dispatched(),
      log: String.split(log, "\n", trim: true),
      workflow: Ash.get!(Workflow, @workflow, authorize?: false).disabled_reason,
      audit: audit()
    }
  end

  # ---------------------------------------------------------------------------

  defp target! do
    Target
    |> Ash.Changeset.for_create(:create, %{org_id: @org, title: "subject", priority: :high, email: "jane@example.test"}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:id, @target)
    |> Ash.create!()
  end

  # The actions are written past the save check: a stored list may hold what today's check refuses.
  defp workflow!(corpus_case) do
    {killed, attrs} = Map.pop(corpus_case.workflow, :killed)

    workflow =
      Workflow
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            org_id: @org,
            name: "corpus",
            status: :active,
            trigger_kind: :resource_event,
            resource_key: @target_key,
            event: :created,
            owner_id: @owner,
            conditions: corpus_case.conditions,
            actions: []
          },
          attrs
        ),
        authorize?: false
      )
      |> Ash.Changeset.force_change_attribute(:id, @workflow)
      |> Ash.create!()

    if killed, do: workflow |> Ash.Changeset.for_update(:operator_kill, %{}, authorize?: false) |> Ash.update!()

    {:ok, step} = Steps.from_actions(corpus_case.actions)
    TestRepo.query!("UPDATE awf_workflow SET awf_steps = $1 WHERE awf_id = $2", [[step], Ecto.UUID.dump!(@workflow)])

    Workflow
    |> Ash.Query.filter(id == ^@workflow)
    |> Ash.Query.ensure_selected([:org_id, :steps, :conditions, :resource_key])
    |> Ash.read_one!(authorize?: false)
  end

  defp args(workflow, delivery, i) do
    record_id = Map.get(delivery, :record_id, @target)

    %{
      "workflow_id" => @workflow,
      "org_id" => @org,
      "event_id" => delivery[:event_id] || "event-#{i}",
      "record_id" => record_id,
      "resource_key" => @target_key,
      "subject_ref" => "samen:target:#{record_id}",
      "event" => delivery[:event] || "created",
      "changed" => [],
      "trigger_kind" => "resource_event",
      "depth" => delivery[:depth] || 0,
      "chain" => delivery[:chain] || []
    }
    |> Definition.put_pin(workflow)
  end

  # The run row names its event only by its dispatch key.
  defp runs do
    events = Map.new(1..9, &{RunRecord.dispatch_key(@workflow, "event-#{&1}"), "event-#{&1}"})

    Run
    |> Ash.Query.filter(org_id == ^@org)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{events[&1.dispatch_key], &1.state, &1.error_kind, plain(&1.outcome)})
    |> Enum.sort()
  end

  defp webhooks do
    for {url, body, headers} <- WebhookHttpAdapter.Test.calls() do
      body = Jason.decode!(body)

      body
      |> Map.take(["delivery_id", "event", "subject_ref", "data"])
      |> Map.put("url", url)
      |> Map.put("signed", List.keymember?(headers, "Samen-Signature", 0))
    end
  end

  defp records do
    Target
    |> Ash.Query.filter(org_id == ^@org)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&Map.take(&1, [:title, :priority, :tags, :owner_id]))
    |> Enum.sort_by(& &1.title)
  end

  defp states(resource), do: resource |> Ash.Query.filter(org_id == ^@org) |> Ash.read!(authorize?: false) |> Enum.map(& &1.state)
  defp count(resource), do: resource |> Ash.Query.filter(org_id == ^@org) |> Ash.count!(authorize?: false)

  # Follow-up events of the run's writes. The subject itself is created before the workflow exists, at depth 0 without a chain.
  defp dispatched do
    Ecto.Query.from(j in Oban.Job, where: j.worker == "Samen.Automation.DispatchWorker", order_by: j.id)
    |> TestRepo.all()
    |> Enum.map(&{&1.args["event"], &1.args["depth"], &1.args["chain"]})
  end

  defp audit, do: TestRepo |> Samen.AuditEvent.for_subject(@workflow) |> Enum.map(& &1.detail)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(map) when is_map(map), do: Map.new(map, &plain_pair/1)
  defp plain(value) when is_binary(value), do: if(value not in @fixed and match?({:ok, _}, Ecto.UUID.cast(value)) and byte_size(value) == 36, do: "<id>", else: value)
  defp plain(value), do: value

  defp plain_pair({"duration_ms", ms}) when is_integer(ms), do: {"duration_ms", "<ms>"}
  defp plain_pair({key, value}), do: {key, plain(value)}
end

defmodule SamenCore.Support.AutomationCorpus.Cases do
  @moduledoc """
  The cases of `SamenCore.Support.AutomationCorpus`, each with what the engine is recorded to do. A change here is a change
  of what a stored workflow does: make it on purpose, together with the change of the engine.
  """

  @workflow "0c000000-0000-4000-8000-000000000003"
  @owner "0c000000-0000-4000-8000-000000000002"
  @absent "0c000000-0000-4000-8000-000000000008"
  @earlier "0c000000-0000-4000-8000-000000000009"
  @target_key "SamenCore.Support.AutomationFixture.Target"

  @notify %{"kind" => "notify", "recipient" => "owner", "event_type" => "workflow.fired"}
  @email %{"kind" => "send_email", "to" => "owner", "template_key" => "welcome"}
  @hook %{"kind" => "webhook", "url" => "https://hooks.example.test/in", "include" => ["priority", "email"]}
  @create %{"kind" => "mutate_record", "mode" => "create", "resource_key" => @target_key, "attrs" => %{"title" => "made", "email" => "made@example.test"}}
  @remind %{"kind" => "enqueue_reminder", "recipient" => "owner", "offset_minutes" => 60}
  @escalate %{"kind" => "escalate", "deadline_minutes" => 60}

  @spec all() :: [map()]
  def all, do: outcomes() ++ failures() ++ records() ++ deliveries() ++ guards() ++ repeats()

  defp outcomes do
    [
      %{name: "one action succeeds", actions: [@notify], expect: %{notified: 1, runs: [succeeded([notified(0)])]}},
      %{name: "a workflow without actions succeeds", actions: [], expect: %{runs: [succeeded([])]}},
      %{
        name: "actions run in their order, and an outcome keeps only the plain values an action answered",
        actions: [probe("a"), probe("b"), probe("c")],
        expect: %{trace: [{:run, "a", 0}, {:run, "b", 1}, {:run, "c", 2}], runs: [succeeded([probed(0, "a"), probed(1, "b"), probed(2, "c")])]}
      },
      %{
        name: "entries that name no action are left out and do not count as a position",
        actions: [%{"name" => "no kind"}, probe("a"), %{"kind" => ""}, probe("b")],
        expect: %{trace: [{:run, "a", 0}, {:run, "b", 1}], runs: [succeeded([probed(0, "a"), probed(1, "b")])]}
      }
    ]
  end

  # Undo runs in reverse (ADR-039 §5.1): the action that ran last is undone first.
  defp failures do
    [
      %{
        name: "a failure undoes the finished actions and runs none after it",
        actions: [probe("a"), probe("b"), probe("c", %{"answer" => "error"}), probe("d")],
        expect: %{
          trace: [{:run, "a", 0}, {:run, "b", 1}, {:run, "c", 2}, {:undo, "b", "b"}, {:undo, "a", "a"}],
          log: [failed_line("write_failed")],
          runs: [failed(:write_failed, [stopped(2, "corpus_probe", "write_failed")])]
        }
      },
      %{
        name: "a failure of the first action undoes nothing",
        actions: [probe("a", %{"answer" => "error"}), probe("b")],
        expect: %{
          trace: [{:run, "a", 0}],
          log: [failed_line("write_failed")],
          runs: [failed(:write_failed, [stopped(0, "corpus_probe", "write_failed")])]
        }
      },
      %{
        name: "an action that raises",
        actions: [probe("a"), probe("b", %{"answer" => "raise"})],
        expect: %{
          trace: [{:run, "a", 0}, {:run, "b", 1}, {:undo, "a", "a"}],
          log: [failed_line("raised")],
          runs: [failed(:raised, [stopped(1, "corpus_probe", "raised")])]
        }
      },
      %{
        name: "an action of no known kind",
        actions: [probe("a"), %{"kind" => "gone"}],
        expect: %{
          trace: [{:run, "a", 0}, {:undo, "a", "a"}],
          log: [failed_line("unknown_action_kind")],
          runs: [failed(:unknown_action_kind, [stopped(1, "gone", "unknown_action_kind")])]
        }
      },
      %{
        name: "a host action with an error kind of its own",
        actions: [probe("a", %{"answer" => "unlisted_error"})],
        expect: %{
          trace: [{:run, "a", 0}],
          log: [failed_line("action_failed")],
          runs: [failed(:action_failed, [stopped(0, "corpus_probe", "host_said_no")])]
        }
      },
      %{
        name: "a host action whose error is no atom",
        actions: [probe("a", %{"answer" => "term_error"})],
        expect: %{
          trace: [{:run, "a", 0}],
          log: [failed_line("action_failed")],
          runs: [failed(:action_failed, [stopped(0, "corpus_probe", "action_failed")])]
        }
      },
      %{
        name: "an undo that fails is on the run and does not stop the others",
        actions: [probe("a", %{"undo" => "error"}), probe("b"), probe("c", %{"answer" => "error"})],
        expect: %{
          trace: [{:run, "a", 0}, {:run, "b", 1}, {:run, "c", 2}, {:undo, "b", "b"}, {:undo, "a", "a"}],
          log: [failed_line("write_failed")],
          runs: [failed(:write_failed, [not_undone(0), stopped(2, "corpus_probe", "write_failed")])]
        }
      },
      %{
        name: "an undo that raises is reported, is on the run and does not stop the others",
        actions: [probe("a", %{"undo" => "raise"}), probe("b"), probe("c", %{"answer" => "error"})],
        expect: %{
          trace: [{:run, "a", 0}, {:run, "b", 1}, {:run, "c", 2}, {:undo, "b", "b"}, {:undo, "a", "a"}],
          log: ["error [Samen.Core] write failed write=compile_undo org=0c000000-0000-4000-8000-000000000001 cause=RuntimeError", failed_line("write_failed")],
          runs: [failed(:write_failed, [not_undone(0), stopped(2, "corpus_probe", "write_failed")])]
        }
      }
    ]
  end

  defp records do
    [
      %{
        name: "a created record stays, and its event carries the depth and the chain",
        actions: [@create],
        deliveries: [%{depth: 1, chain: [@earlier]}],
        expect: %{
          records: [%{title: "made", priority: :normal, tags: [], owner_id: nil}, %{title: "subject", priority: :high, tags: [], owner_id: nil}],
          dispatched: [{"created", 2, [@earlier, @workflow]}],
          runs: [
            succeeded([
              done(0, "mutate_record", %{"kind" => "mutate_record", "mode" => "create", "record_id" => "<id>", "resource_key" => @target_key})
            ])
          ]
        }
      },
      %{
        name: "a created record is removed by the undo",
        actions: [@create, probe("a", %{"answer" => "error"})],
        expect: %{
          trace: [{:run, "a", 1}],
          log: [failed_line("write_failed")],
          dispatched: [{"created", 1, [@workflow]}],
          runs: [failed(:write_failed, [stopped(1, "corpus_probe", "write_failed")])]
        }
      },
      %{
        name: "changes of the subject are not undone",
        actions: [
          %{"kind" => "mutate_record", "mode" => "update", "attrs" => %{"priority" => "low"}},
          %{"kind" => "assign_owner", "user_id" => "workflow_owner"},
          %{"kind" => "add_tag", "tag" => "seen"},
          probe("a", %{"answer" => "error"})
        ],
        expect: %{
          trace: [{:run, "a", 3}],
          log: [failed_line("write_failed")],
          records: [%{title: "subject", priority: :low, tags: ["seen"], owner_id: @owner}],
          runs: [failed(:write_failed, [stopped(3, "corpus_probe", "write_failed")])]
        }
      },
      %{
        name: "a reminder and an escalation are opened",
        actions: [@remind, @escalate],
        expect: %{
          reminders: [:scheduled],
          escalations: [:open],
          runs: [
            succeeded([
              done(0, "enqueue_reminder", %{"kind" => "enqueue_reminder", "reminder_id" => "<id>"}),
              done(1, "escalate", %{"kind" => "escalate", "escalation_id" => "<id>"})
            ])
          ]
        }
      },
      %{
        name: "a reminder and an escalation are withdrawn by the undo",
        actions: [@remind, @escalate, probe("a", %{"answer" => "error"})],
        expect: %{
          trace: [{:run, "a", 2}],
          log: [failed_line("write_failed")],
          reminders: [:cancelled],
          escalations: [:cancelled],
          runs: [failed(:write_failed, [stopped(2, "corpus_probe", "write_failed")])]
        }
      },
      %{
        name: "an escalation that cannot be opened",
        actions: [Map.put(@escalate, "chain", ["owner"])],
        expect: %{log: [failed_line("escalate_failed")], runs: [failed(:escalate_failed, [stopped(0, "escalate", "escalate_failed")])]}
      }
    ]
  end

  defp deliveries do
    [
      %{
        name: "each email has the id of its workflow, event and position",
        actions: [@email, @notify, @email],
        deliveries: [%{}, %{}],
        expect: %{
          results: [:ok, :ok],
          notified: 2,
          trace: [
            {:email, "ce7f34af-df04-85bf-a88c-2115f122430e", @owner},
            {:email, "82f6ecc5-e1e7-83ba-9adf-2500316709c4", @owner},
            {:email, "0521e0c4-7a67-882b-a977-8d469aa6fce1", @owner},
            {:email, "74162125-d085-88e0-95a6-283cd046af38", @owner}
          ],
          runs: [succeeded("event-1", [emailed(0), notified(1), emailed(2)]), succeeded("event-2", [emailed(0), notified(1), emailed(2)])]
        }
      },
      %{
        name: "a suppressed email fails the run, and a notification already sent stays",
        actions: [@notify, @email],
        email: :suppressed,
        expect: %{notified: 1, log: [failed_line("suppressed")], runs: [failed(:suppressed, [stopped(1, "send_email", "suppressed")])]}
      },
      %{
        name: "each webhook has the id of its workflow, event and position",
        actions: [@hook, @notify, @hook],
        deliveries: [%{}, %{}],
        expect: %{
          results: [:ok, :ok],
          notified: 2,
          webhooks: [
            posted("aa14e1bee5a6260957bde6a85b08cfbf08394245da69f77e6662f79c68c229e0"),
            posted("fb459be8b0466260b5bb0afa132bc2969e1061a8c2e04f2069ea6a0f48a6a015"),
            posted("71b2b457374d66b378a574bd788ad651e959d6420c750ff936c3562154699f7d"),
            posted("a5bb6770283bdde2faaa98789a55e2763b8d23c68d48b20e1b7c64660beb5082")
          ],
          runs: [succeeded("event-1", [delivered(0), notified(1), delivered(2)]), succeeded("event-2", [delivered(0), notified(1), delivered(2)])]
        }
      },
      %{
        name: "a webhook the receiver refuses",
        actions: [@hook],
        webhook: {:error, {:http_status, 503}},
        expect: %{
          webhooks: [posted("aa14e1bee5a6260957bde6a85b08cfbf08394245da69f77e6662f79c68c229e0")],
          log: [failed_line("delivery_failed")],
          runs: [failed(:delivery_failed, [stopped(0, "webhook", "http_503")])]
        }
      },
      %{
        name: "a webhook whose connection fails",
        actions: [@hook],
        webhook: {:error, {:failed_connect, []}},
        expect: %{
          webhooks: [posted("aa14e1bee5a6260957bde6a85b08cfbf08394245da69f77e6662f79c68c229e0")],
          log: [failed_line("delivery_failed")],
          runs: [failed(:delivery_failed, [stopped(0, "webhook", "delivery_failed")])]
        }
      }
    ]
  end

  defp guards do
    [
      %{name: "conditions that hold", actions: [@notify], conditions: [priority("high")], expect: %{notified: 1, runs: [succeeded([notified(0)])]}},
      %{name: "conditions that do not hold", actions: [@notify], conditions: [priority("low")], expect: %{runs: [skipped(:conditions_unmet)]}},
      %{name: "the subject is gone", actions: [@notify], deliveries: [%{record_id: @absent}], expect: %{runs: [skipped(:no_subject_record)]}},
      %{
        name: "the subject is gone because it was destroyed",
        actions: [@notify],
        deliveries: [%{record_id: @absent, event: "destroyed"}],
        expect: %{notified: 1, runs: [succeeded([notified(0)])]}
      },
      %{
        name: "an event without a record, and an action that needs one",
        actions: [@notify, %{"kind" => "add_tag", "tag" => "seen"}],
        deliveries: [%{record_id: nil}],
        expect: %{notified: 1, log: [failed_line("no_subject_record")], runs: [failed(:no_subject_record, [stopped(1, "add_tag", "no_subject_record")])]}
      },
      %{name: "a paused workflow", actions: [@notify], workflow: %{status: :paused}, expect: %{runs: [skipped(:killed)]}},
      %{name: "a workflow the operator stopped", actions: [@notify], workflow: %{killed: true}, expect: %{workflow: :operator, runs: [skipped(:killed)]}},
      %{name: "a workflow without an owner", actions: [@notify], workflow: %{owner_id: nil}, expect: %{runs: [skipped(:owner_unavailable)]}}
    ]
  end

  defp repeats do
    [
      %{
        name: "an event delivered again after its run ended runs once",
        actions: [probe("a")],
        deliveries: [%{event_id: "event-1"}, %{event_id: "event-1"}, %{event_id: "event-1", attempt: 2}],
        expect: %{results: [:ok, :ok, :ok], trace: [{:run, "a", 0}], runs: [succeeded([probed(0, "a")])]}
      },
      %{name: "a run another job has started is left to it", actions: [probe("a")], deliveries: [%{started: true}], expect: %{runs: [{"event-1", :running, nil, []}]}},
      %{
        name: "a retry after the run was interrupted ends it and repeats nothing",
        actions: [probe("a")],
        deliveries: [%{started: true, attempt: 2}],
        expect: %{
          log: ["error [Samen.Core] write failed write=run_worker_interrupted org=0c000000-0000-4000-8000-000000000001 cause=stopped_part_way"],
          runs: [failed(:internal_error, [])]
        }
      },
      %{
        name: "as many runs as the limit allows",
        actions: [probe("a")],
        limit: 2,
        deliveries: [%{}, %{}],
        expect: %{
          results: [:ok, :ok],
          trace: [{:run, "a", 0}, {:run, "a", 0}],
          runs: [succeeded("event-1", [probed(0, "a")]), succeeded("event-2", [probed(0, "a")])]
        }
      },
      %{
        name: "one run more than the limit stops the workflow, and the next is skipped",
        actions: [probe("a")],
        limit: 2,
        deliveries: [%{}, %{}, %{}, %{}],
        expect: %{
          results: [:ok, :ok, :ok, :ok],
          trace: [{:run, "a", 0}, {:run, "a", 0}, {:run, "a", 0}],
          workflow: :rate_tripped,
          # The admins are told once.
          notified: 1,
          audit: ["automation.workflow.rate_tripped count=3 window_s=60 limit=2"],
          runs: [
            succeeded("event-1", [probed(0, "a")]),
            succeeded("event-2", [probed(0, "a")]),
            succeeded("event-3", [probed(0, "a")]),
            {"event-4", :skipped, :killed, []}
          ]
        }
      }
    ]
  end

  # ---------------------------------------------------------------------------

  defp probe(name, extra \\ %{}), do: Map.merge(%{"kind" => "corpus_probe", "name" => name}, extra)
  defp priority(value), do: %{"attribute" => "priority", "op" => "eq", "values" => [value]}

  defp succeeded(event \\ "event-1", outcomes), do: {event, :succeeded, nil, outcomes}
  defp failed(kind, outcomes), do: {"event-1", :failed, kind, outcomes}
  defp skipped(kind), do: {"event-1", :skipped, kind, []}

  defp done(index, kind, meta), do: %{"index" => index, "kind" => kind, "status" => "succeeded", "meta" => meta, "duration_ms" => "<ms>"}
  defp probed(index, name), do: done(index, "corpus_probe", %{"kind" => "corpus_probe", "name" => name})
  defp notified(index), do: done(index, "notify", %{"kind" => "notify", "status" => "sent", "notification_id" => "<id>"})
  defp emailed(index), do: done(index, "send_email", %{"kind" => "send_email", "status" => "sent", "provider_message_id" => "provider-message"})
  defp delivered(index), do: done(index, "webhook", %{"kind" => "webhook", "status" => "delivered", "http_status" => 200})

  defp stopped(index, kind, error_kind), do: %{"index" => index, "kind" => kind, "status" => "failed", "error_kind" => error_kind}
  defp not_undone(index), do: %{"index" => index, "kind" => "corpus_probe", "status" => "compensation_failed", "error_kind" => "write_failed"}

  defp failed_line(error_kind), do: "warning [Automation.Engine] workflow #{@workflow} action(s) failed: error_kind=#{error_kind}"

  defp posted(delivery_id) do
    %{
      "delivery_id" => delivery_id,
      "event" => "created",
      "subject_ref" => "samen:target:0c000000-0000-4000-8000-000000000004",
      "data" => %{"priority" => "high"},
      "url" => "https://hooks.example.test/in",
      "signed" => true
    }
  end
end
