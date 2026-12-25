defmodule Samen.Automation.StepsTest do
  @moduledoc """
  The step form of a workflow (ADR-061): what is a definition (`Samen.Automation.Steps.Validate`), how a workflow with a list
  of actions becomes one (`Samen.Automation.Steps.from_flat/1`), and the dry run over the stored ones
  (`mix samen.automation.convert`). Every refusal has a control beside it.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Mix.Tasks.Samen.Automation.Convert, as: Task
  alias Samen.Automation.{Action, Convert, Definition, NonPiiPredicates, Steps}
  alias Samen.Automation.Steps.Validate
  alias SamenCore.Support.AutomationFixture.Workflow
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @notify %{"kind" => "notify", "recipient" => "owner"}

  # The field check reads the reviewed clearances from the database.
  setup do
    Samen.TestSandbox.shared!(TestRepo)
    {:ok, org: Ash.UUID.generate()}
  end

  # ── building steps ──────────────────────────────────────────────────────────────────────────────────────────────

  defp outcome(key, to), do: %{"key" => key, "label" => nil, "to" => to}

  defp step(key, kind, config, outcomes) do
    %{"key" => key, "kind" => kind, "title" => nil, "config" => config, "outcomes" => for({k, to} <- outcomes, do: outcome(to_string(k), to))}
  end

  defp actions(key, to, actions \\ [@notify]), do: step(key, "actions", %{"actions" => actions}, ok: to, failed: "end_failed")
  defp wait(key, to, config \\ %{"mode" => "for", "minutes" => 60}), do: step(key, "wait", config, done: to)
  defp condition(key, yes, no, attribute), do: step(key, "condition", %{"conditions" => [%{"attribute" => attribute, "op" => "not_nil"}]}, true: yes, false: no)
  defp person(key, config, outcomes), do: step(key, "person", config, outcomes)

  defp judge(steps), do: Validate.check(steps, @target_key)
  defp reasons({:error, problems}), do: Enum.map(problems, &{&1.step, &1.reason})

  # ── the rules ───────────────────────────────────────────────────────────────────────────────────────────────────

  describe "a definition" do
    test "may use every kind of step, branch, and come back over a wait" do
      steps = [
        condition("open", "tell", "end", "priority"),
        actions("tell", "ask"),
        person("ask", %{"role" => "admin", "timeout_minutes" => 1440}, approve: "end", reject: "end_failed", timeout: "pause"),
        wait("pause", "tell")
      ]

      assert judge(steps) == :ok
    end

    test "a loop on which nothing waits is refused; with a wait or a person on it, it is accepted" do
      assert reasons(judge([actions("a", "b"), actions("b", "a")])) == [{1, :loop_without_wait}, {2, :loop_without_wait}]
      assert reasons(judge([actions("a", "a")])) == [{1, :loop_without_wait}]
      # A wait elsewhere does not cover a loop beside it.
      assert reasons(judge([wait("w", "a"), actions("a", "a")])) == [{2, :loop_without_wait}]

      assert judge([actions("a", "w"), wait("w", "a")]) == :ok
      assert judge([actions("a", "p"), person("p", %{"role" => "member"}, again: "a", stop: "end")]) == :ok
    end

    test "a step no path reaches is refused; the same step is accepted once an outcome leads to it" do
      assert reasons(judge([actions("a", "end"), actions("b", "end")])) == [{2, :unreachable}]
      assert judge([actions("a", "b"), actions("b", "end")]) == :ok
    end

    test "an outcome leads to a step that exists or to an end" do
      assert reasons(judge([actions("a", "nowhere")])) == [{1, :unknown_target}]
      for to <- ["end", "end_failed"], do: assert(judge([actions("a", to)]) == :ok)
    end

    test "two outcomes of a step may lead to the same step" do
      both = person("p", %{"role" => "admin"}, yes: "b", no: "b")
      assert judge([both, actions("b", "end")]) == :ok
      assert reasons(judge([person("p", %{"role" => "admin"}, yes: "b", no: "nowhere"), actions("b", "end")])) == [{1, :unknown_target}]
    end

    test "every step has a key of its own and a known kind" do
      assert reasons(judge([actions("a", "a"), actions("a", "end")])) == [{1, :duplicate_key}, {2, :duplicate_key}]
      for key <- ["end", "end_failed", "A", "1a", "", "a b", nil, "a\n"], do: assert(reasons(judge([actions(key, "end")])) == [{1, :invalid_key}])
      assert reasons(judge([step("a", "sleep", %{}, done: "end")])) == [{1, :unknown_kind}]
      assert reasons(judge([Map.put(actions("a", "end"), "retry", 3)])) == [{1, :unknown_field}]
      assert reasons(judge(["a"])) == [{1, :invalid_step}]
      assert reasons(judge([])) == [{nil, :no_steps}]
      assert reasons(judge(%{})) == [{nil, :invalid_steps}]
    end

    test "one key twice is a problem of the two steps that have it, and of no other" do
      steps = [actions("a", "b"), actions("b", "end"), actions("b", "end")]
      assert reasons(judge(steps)) == [{2, :duplicate_key}, {3, :duplicate_key}]
    end

    test "a title has at most 200 characters, and the label of an outcome 80; both are valid text" do
      title = fn title -> judge([Map.put(actions("a", "end"), "title", title)]) end
      label = fn label -> judge([step("a", "wait", %{"mode" => "for", "minutes" => 1}, []) |> Map.put("outcomes", [Map.put(outcome("done", "end"), "label", label)])]) end

      for {judge, most, reason} <- [{title, 200, :invalid_title}, {label, 80, :invalid_outcome}] do
        for text <- [nil, "", String.duplicate("é", most)], do: assert(judge.(text) == :ok)
        for text <- [String.duplicate("é", most + 1), <<255>>, 5, %{}], do: assert(reasons(judge.(text)) == [{1, reason}])
      end
    end

    test "a configuration has the fields of its kind and no other" do
      more = fn step -> put_in(step, ["config", "more"], 1) end
      reminder = person("a", %{"role" => "admin"}, done: "end")
      wait = wait("a", "end", %{"mode" => "for", "minutes" => 1})

      for step <- [actions("a", "end"), condition("a", "end", "end", "priority"), reminder, wait] do
        assert judge([step]) == :ok
        assert reasons(judge([more.(step)])) == [{1, :invalid_config}]
      end

      assert reasons(judge([put_in(actions("a", "end"), ["config", "actions"], %{})])) == [{1, :invalid_config}]
      for name <- [nil, 5, ""], do: assert(reasons(judge([wait("a", "end", %{"mode" => "until", "attribute" => name})])) == [{1, :invalid_config}])
    end

    test "an outcome has a key and a target that are text" do
      for broken <- [%{"to" => 5}, %{"to" => nil}, %{"key" => 5}, %{"key" => nil}] do
        step = Map.update!(actions("a", "end"), "outcomes", fn [ok | rest] -> [Map.merge(ok, broken) | rest] end)
        assert reasons(judge([step])) == [{1, :invalid_outcome}]
      end
    end

    test "a wait for a date or an event needs a resource that is there" do
      date = [wait("a", "end", %{"mode" => "until", "attribute" => "updated_at"})]
      event = [step("a", "wait", %{"mode" => "event", "event" => "updated", "timeout_minutes" => 60}, done: "end", timeout: "end")]

      for resource <- [nil, "No.Such.Resource"] do
        assert {:error, [%{step: 1}]} = Validate.check(date, resource)
        assert reasons(Validate.check(event, resource)) == [{1, :resource_sends_no_events}]
      end
    end

    test "each kind has its own outcomes" do
      assert reasons(judge([step("a", "actions", %{"actions" => []}, ok: "end")])) == [{1, :wrong_outcomes}]
      assert reasons(judge([step("a", "wait", %{"mode" => "for", "minutes" => 1}, done: "end", timeout: "end")])) == [{1, :wrong_outcomes}]

      event = %{"mode" => "event", "event" => "updated", "timeout_minutes" => 60}
      assert reasons(judge([step("a", "wait", event, done: "end")])) == [{1, :wrong_outcomes}]
      assert judge([step("a", "wait", event, done: "end", timeout: "end_failed")]) == :ok

      twice = Map.put(actions("a", "end"), "outcomes", [outcome("ok", "end"), outcome("ok", "end_failed")])
      assert reasons(judge([twice])) == [{1, :duplicate_outcome}]
    end

    test "a person step names one role or one member, has choices, and a timeout only together with its minutes" do
      choice = [done: "end"]
      for who <- [%{"role" => "owner"}, %{"user_id" => Ash.UUID.generate()}], do: assert(judge([person("p", who, choice)]) == :ok)

      for who <- [%{}, %{"role" => "viewer"}, %{"user_id" => "me"}, %{"role" => "admin", "user_id" => Ash.UUID.generate()}],
          do: assert(reasons(judge([person("p", who, choice)])) == [{1, :invalid_person}])

      assert reasons(judge([person("p", %{"role" => "admin"}, done: "end", timeout: "end")])) == [{1, :wrong_outcomes}]
      assert reasons(judge([person("p", %{"role" => "admin", "timeout_minutes" => 5}, choice)])) == [{1, :wrong_outcomes}]
      assert reasons(judge([person("p", %{"role" => "admin", "timeout_minutes" => 5}, timeout: "end")])) == [{1, :no_choice}]
    end

    test "the limits: 75 steps, 10 actions in a step, 6 choices, 365 days; each is accepted at the limit" do
      chain = fn n -> for i <- 1..n, do: actions("s#{i}", if(i == n, do: "end", else: "s#{i + 1}")) end
      assert judge(chain.(75)) == :ok
      assert reasons(judge(chain.(76))) == [{nil, :too_many_steps}]

      assert judge([actions("a", "end", List.duplicate(@notify, 10))]) == :ok
      assert reasons(judge([actions("a", "end", List.duplicate(@notify, 11))])) == [{1, :too_many_actions}]

      choices = fn n -> for i <- 1..n, do: {"c#{i}", "end"} end
      assert judge([person("p", %{"role" => "admin"}, choices.(6))]) == :ok
      assert reasons(judge([person("p", %{"role" => "admin"}, choices.(7))])) == [{1, :too_many_choices}]

      minutes = fn n -> %{"mode" => "for", "minutes" => n} end
      assert judge([wait("w", "end", minutes.(365 * 24 * 60))]) == :ok
      assert reasons(judge([wait("w", "end", minutes.(365 * 24 * 60 + 1))])) == [{1, :wait_too_long}]
      for n <- [0, -5, "60", nil], do: assert(reasons(judge([wait("w", "end", minutes.(n))])) == [{1, :invalid_minutes}])
    end

    test "a protected field is refused wherever in a step it stands; an eligible one is accepted there" do
      places = fn attribute ->
        [
          [condition("a", "end", "end", attribute)],
          [actions("a", "end", [%{"kind" => "mutate_record", "mode" => "update", "attrs" => %{"title" => "{{subject.#{attribute}}}"}}])]
        ]
      end

      for steps <- places.("priority"), do: assert(judge(steps) == :ok)
      # A wait is for a date.
      until = fn attribute -> [wait("a", "end", %{"mode" => "until", "attribute" => attribute})] end
      assert judge(until.("updated_at")) == :ok
      assert reasons(judge(until.("priority"))) == [{1, :field_not_a_date}]
      assert reasons(judge(until.("email"))) == [{1, :field_not_eligible}]
      for steps <- places.("email"), do: assert(reasons(judge(steps)) == [{1, :field_not_eligible}])

      # Not only in the first step.
      assert reasons(judge([actions("a", "b"), condition("b", "end", "end", "email")])) == [{2, :field_not_eligible}]
    end

    test "an action its own module refuses is refused in a step; a complete one is accepted" do
      assert reasons(judge([actions("a", "end", [@notify, %{"kind" => "webhook"}])])) == [{1, :action_refused}]
      assert reasons(judge([actions("a", "end", [%{"kind" => "launch"}])])) == [{1, :action_refused}]
      assert judge([actions("a", "end", [%{"kind" => "webhook", "url" => "https://hooks.example.com/in"}])]) == :ok
    end

    test "a refusal repeats no configured value" do
      {:error, [problem]} = judge([actions("a", "end", [%{"kind" => "webhook", "url" => "ftp://user:s3cret@example.com"}])])
      assert Validate.message(problem) == "step 1 is refused: action_refused"
    end
  end

  # ── the conversion ──────────────────────────────────────────────────────────────────────────────────────────────

  describe "the conversion of a workflow with a list of actions" do
    test "is one step with the same actions, that ends the run as today" do
      assert {:ok, %{steps: [step], unknown: []}} = Steps.from_flat(%{actions: [@notify], conditions: [], resource_key: nil})
      assert %{"key" => "s1", "kind" => "actions", "config" => %{"actions" => [@notify]}} = step
      assert Enum.map(step["outcomes"], &{&1["key"], &1["to"]}) == [{"ok", "end"}, {"failed", "end_failed"}]
    end

    test "an action of an unknown kind survives and is reported; a known one converts silently" do
      launch = %{"kind" => "launch", "target" => "moon"}
      assert {:ok, %{steps: [step], unknown: [%{position: 2, kind: "launch"}]}} = Steps.from_flat(%{actions: [@notify, launch]})
      assert step["config"]["actions"] == [@notify, launch]
      assert {:ok, %{unknown: []}} = Steps.from_flat(%{actions: [@notify]})
      assert {:ok, %{unknown: [%{position: 1, kind: nil}]}} = Steps.from_flat(%{actions: [%{"to" => "x"}]})
    end

    test "a stored value that is no list of actions is refused, never converted to no actions" do
      for actions <- ["notify", [@notify, "x"], %{"kind" => "notify"}], do: assert(Steps.from_flat(%{actions: actions}) == {:error, :invalid_actions})
      assert {:ok, %{steps: [%{"config" => %{"actions" => []}}]}} = Steps.from_flat(%{actions: []})
    end

    property "yields the same actions in the same order, leaves the conditions alone, and is a definition" do
      scalar = one_of([string(:alphanumeric, max_length: 12), integer(), boolean(), constant(nil)])
      name = string(?a..?z, min_length: 1, max_length: 8)

      action =
        gen all kind <- one_of([member_of(Action.kinds()), string(:alphanumeric, max_length: 6)]),
                config <- map_of(name, one_of([scalar, list_of(scalar, max_length: 3), map_of(name, scalar, max_length: 3)]), max_length: 4) do
          Map.put(config, "kind", kind)
        end

      condition =
        gen all attribute <- name, op <- member_of(["eq", "neq", "in", "changed"]), values <- list_of(scalar, max_length: 3) do
          %{"attribute" => attribute, "op" => op, "values" => values}
        end

      check all actions <- list_of(action, max_length: 10), conditions <- list_of(condition, max_length: 3) do
        workflow = %{actions: actions, conditions: conditions, resource_key: @target_key}
        before = Definition.flat(workflow)

        assert {:ok, %{steps: [step] = steps, unknown: unknown}} = Steps.from_flat(workflow)
        assert step["config"]["actions"] == before["actions"]
        assert %{"conditions" => ^conditions, "steps" => ^steps} = Definition.snapshot(workflow)
        assert Validate.shape(steps) == :ok
        assert Enum.map(unknown, & &1.position) == for({a, i} <- Enum.with_index(actions, 1), a["kind"] not in Action.kinds(), do: i)
      end
    end

    test "the digest of the flat fields tells a later edit from the version that was converted" do
      workflow = %{actions: [@notify], conditions: [], resource_key: nil}
      assert Steps.flat_digest(workflow) == Steps.flat_digest(%{workflow | actions: [%{kind: :notify, recipient: "owner"}]})
      refute Steps.flat_digest(workflow) == Steps.flat_digest(%{workflow | actions: []})
    end
  end

  # ── stored rows ─────────────────────────────────────────────────────────────────────────────────────────────────

  describe "stored workflows" do
    defp create(org, attrs), do: org |> changeset(attrs) |> Ash.create()

    defp changeset(org, attrs) do
      Ash.Changeset.for_create(
        Workflow,
        :create,
        Map.merge(%{org_id: org, name: "secret plan", trigger_kind: :manual, resource_key: @target_key}, attrs),
        authorize?: false
      )
    end

    defp store_actions!(workflow, actions) do
      TestRepo.query!("UPDATE awf_workflow SET awf_actions = $1 WHERE awf_id = $2", [actions, Ecto.UUID.dump!(workflow.id)])
    end

    test "the two actions a person saves with accept steps; none accepts the digest, which is the engine's own", %{org: org} do
      accepting = fn name -> for %{accept: accept} = action <- Ash.Resource.Info.actions(Workflow), is_list(accept), name in accept, do: action.name end
      assert Enum.sort(accepting.(:steps)) == [:create, :update]
      assert accepting.(:steps_from_digest) == []

      assert {:ok, %{steps: [%{"key" => "a"}]}} = create(org, %{steps: [actions("a", "end")]})
      assert {:error, _} = create(org, %{steps_from_digest: "x"})
    end

    test "the resource checks steps on every write, and stores them as they were given", %{org: org} do
      assert Enum.any?(Ash.Resource.Info.validations(Workflow), &match?({Validate, _}, &1.validation))
      write = fn steps -> org |> changeset(%{}) |> Ash.Changeset.force_change_attribute(:steps, steps) end

      assert {:error, field: :steps, message: "step 1 is refused: unknown_target"} = Validate.validate(write.([actions("a", "nowhere")]), [], %{})

      steps = [actions("a", "b"), wait("b", "end")]
      assert Validate.validate(write.(steps), [], %{}) == :ok
      assert Validate.validate(changeset(org, %{}), [], %{}) == :ok

      workflow = Ash.create!(write.(steps))
      assert %{steps: ^steps} = Ash.get!(Workflow, workflow.id, authorize?: false)
    end

    test "the dry run counts, names what does not convert by id and reason, and changes nothing", %{org: org} do
      {:ok, plain} = create(org, %{actions: [@notify]})
      {:ok, unknown} = create(org, %{})
      {:ok, long} = create(org, %{actions: List.duplicate(@notify, 11)})
      store_actions!(unknown, [@notify, %{"kind" => "launch", "target" => "moon"}])
      before = TestRepo.query!("SELECT * FROM awf_workflow ORDER BY awf_id").rows

      assert {:ok, report} = Convert.dry_run(workflow_module: Workflow)
      assert %{checked: 3, converts: 2} = report
      assert [%{id: id, org_id: ^org}] = report.unknown
      assert id == unknown.id
      assert Enum.map(report.refused, & &1.id) == [long.id]

      text = Enum.join(Task.format(report), "\n")
      assert text =~ "3 workflow(s) checked, 2 convert, 1 refused; nothing was changed"
      assert text =~ "refused workflow #{long.id} org #{org}: step 1 is refused: too_many_actions"
      assert text =~ "reported workflow #{unknown.id} org #{org}: action 2 is of a kind this app does not register; it is kept"
      refute text =~ plain.id
      for hidden <- ["secret plan", "launch", "moon"], do: refute(text =~ hidden)

      assert TestRepo.query!("SELECT * FROM awf_workflow ORDER BY awf_id").rows == before
      assert Convert.dry_run(workflow_module: nil) == {:error, :no_automation_module}
    end

    test "the field check walks every step, as it does for the list of actions" do
      assert NonPiiPredicates.check_steps([condition("a", "end", "end", "priority")], @target_key) == :ok
      assert {:error, :condition, "email", _} = NonPiiPredicates.check_steps([condition("a", "end", "end", "email")], @target_key)
    end
  end
end
