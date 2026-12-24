defmodule Samen.Automation.EditTest do
  @moduledoc """
  A save from an editor (ADR-061 §6): of two people who started from one version the second is refused, and nobody changes
  what a workflow does with more rights than they hold. Every refusal has a control beside it.
  """
  use ExUnit.Case, async: false

  alias Samen.Automation.Definition
  alias Samen.Automation.Steps.Validate
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus}
  alias SamenCore.Support.AutomationFixture.{Run, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @taken "changed by somebody else"

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    AutomationCorpus.setup!()
    owner = someone(:owner)
    {:ok, owner: owner, org: owner.org, workflow: create!(owner)}
  end

  defp someone(role, org \\ Ash.UUID.generate()) do
    id = Ash.UUID.generate()
    AgentMembershipFixture.register(id, org, role)
    %{org: org, id: id, scope: Samen.Scope.new(%{id: id, org_id: org, role: role})}
  end

  defp step(key, to, title \\ nil),
    do: %{
      "key" => key,
      "kind" => "actions",
      "title" => title,
      "config" => %{"actions" => [%{"kind" => "notify"}]},
      "outcomes" => [%{"key" => "ok", "label" => nil, "to" => to}, %{"key" => "failed", "label" => nil, "to" => "end_failed"}]
    }

  defp two(title), do: [step("a", "b", title), step("b", "end")]

  defp create!(owner) do
    attrs = %{org_id: owner.org, owner_id: owner.id, name: "wf", status: :active, trigger_kind: :manual, resource_key: @target_key, steps: two("first")}
    Workflow |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
  end

  defp stored(workflow), do: Ash.get!(Workflow, workflow.id, authorize?: false)
  defp save(person, workflow, attrs), do: workflow |> Ash.Changeset.for_update(:update, attrs, scope: person.scope) |> Ash.update()
  defp refused({:error, error}), do: Exception.message(error)

  describe "a save that says which version it started from" do
    test "is stored while that is the version, and refused once somebody else saved; the first save stays", ctx do
      read = stored(ctx.workflow)
      version = Definition.version(read)
      assert {:ok, first} = save(ctx.owner, read, %{steps: two("mine"), based_on: version})

      # The second person still holds the row as it was.
      for attrs <- [%{steps: two("theirs")}, %{name: "theirs"}, %{conditions: []}],
          do: assert(refused(save(ctx.owner, read, Map.put(attrs, :based_on, version))) =~ @taken)

      assert [%{"title" => "mine"}, _b] = stored(ctx.workflow).steps
      assert {:ok, _} = save(ctx.owner, first, %{steps: two("again"), based_on: Definition.version(first)})
      assert [%{"title" => "again"}, _b] = stored(ctx.workflow).steps
    end

    test "names the version in its error, so that a page can tell it from a refused value", ctx do
      assert {:error, %{errors: [error]}} = save(ctx.owner, stored(ctx.workflow), %{name: "x", based_on: "another"})
      assert error.field == :based_on
      assert {:error, %{errors: [%{field: :name}]}} = save(ctx.owner, stored(ctx.workflow), %{name: nil, based_on: Definition.version(stored(ctx.workflow))})
    end

    test "is refused when the workflow is gone", ctx do
      read = stored(ctx.workflow)
      Ash.destroy!(read, authorize?: false)
      attrs = %{name: "x", based_on: Definition.version(read)}
      assert {:error, _} = save(ctx.owner, read, attrs)
      assert refused(read |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()) =~ "not there any more"
    end

    test "is not held up by a pause, and one without a version is not judged", ctx do
      read = stored(ctx.workflow)
      {:ok, _} = save(ctx.owner, read, %{status: :paused})
      assert {:ok, _} = save(ctx.owner, read, %{name: "renamed", based_on: Definition.version(read)})
      assert {:ok, _} = save(ctx.owner, read, %{name: "renamed again"})
    end
  end

  describe "the version" do
    test "is another one for each field an editor shows, and for no other", ctx do
      row = stored(ctx.workflow)
      version = Definition.version(row)

      shown = [name: "x", trigger_kind: :schedule, resource_key: nil, event: :updated, schedule_cron: "0 3 * * *", conditions: [%{"attribute" => "priority"}], actions: [], steps: two("x")]
      for {field, value} <- shown, do: assert(Definition.version(Map.put(row, field, value)) != version, "#{field}")
      for {field, value} <- [status: :draft, owner_id: nil, next_fire_at: DateTime.utc_now()], do: assert(Definition.version(Map.put(row, field, value)) == version, "#{field}")
    end
  end

  describe "the steps of a workflow that acts for an owner" do
    test "are not changed by an admin, who holds fewer rights; the owner changes them, and an admin those of an admin", ctx do
      admin = someone(:admin, ctx.org)
      assert refused(save(admin, stored(ctx.workflow), %{steps: two("more")})) =~ "higher role than yours"
      assert [%{"title" => "first"}, _b] = stored(ctx.workflow).steps

      assert {:ok, _} = save(admin, stored(ctx.workflow), %{name: "a name is no act"})
      assert {:ok, _} = save(ctx.owner, stored(ctx.workflow), %{steps: two("more")})
      assert {:ok, _} = save(admin, stored(create!(admin)), %{steps: two("more")})
    end
  end

  describe "a run under way" do
    test "keeps the steps it started with when the workflow is saved", ctx do
      waiting = [%{"key" => "w", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 60}, "outcomes" => [%{"key" => "done", "label" => nil, "to" => "end"}]}]
      {:ok, workflow} = save(ctx.owner, stored(ctx.workflow), %{steps: waiting, resource_key: @target_key})
      {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: ctx.org, resource_key: @target_key, record_id: nil, subject_ref: "samen:workflow:#{workflow.id}:manual"})
      SamenCore.Support.AutomationDrain.all()
      assert [%{state: :waiting, definition: pinned} = run] = Ash.read!(Run, authorize?: false)
      assert {:ok, 1} = Samen.Automation.Runs.count_open(workflow.id)

      {:ok, _} = save(ctx.owner, stored(workflow), %{steps: two("new"), based_on: Definition.version(stored(workflow))})
      assert %{state: :waiting, current_step: "w", definition: ^pinned} = Ash.get!(Run, run.id, authorize?: false)
    end
  end

  test "the people the steps name are judged for a page as they are at a save", ctx do
    ask = fn id -> [Map.merge(step("a", "end"), %{"kind" => "person", "config" => %{"user_id" => id}})] end
    assert Validate.members(ask.(ctx.owner.id), ctx.org) == :ok
    assert Validate.members(ask.(someone(:owner).id), ctx.org) == {:error, [%{step: 1, reason: :not_a_member}]}
    assert Validate.members([step("a", "end") | ask.(someone(:owner).id)], ctx.org) == {:error, [%{step: 2, reason: :not_a_member}]}
  end

  test "a date is a field a step can wait for" do
    for name <- ["inserted_at", "updated_at"], do: assert(Validate.date?(name, @target_key))
    for name <- ["priority", "no_such_field"], do: refute(Validate.date?(name, @target_key))
    refute Validate.date?("inserted_at", nil)
  end
end
