defmodule Driftwood.AutomationExampleTest do
  @moduledoc """
  The example workflow of the demo data ("Credit check for a customer") does what it says: started on a company it asks an admin, tells
  the owner, waits until that company is changed, and ends.
  """
  use Driftwood.DataCase, async: false

  require Ash.Query

  alias Samen.Scopes.Automation.{Run, Transition, Workflow}
  alias Samen.Scopes.Crm.Company
  alias Driftwood.Seeds
  alias Samen.Automation.Decide
  alias Samen.Scopes.Identity.Membership

  setup do
    org = Ecto.UUID.generate()
    :ok = Seeds.run(org)
    Seeds.demo_all(org)
    [workflow] = rows(Workflow, org)
    {:ok, org: org, workflow: workflow, owner: scope(org, workflow.owner_id)}
  end

  defp rows(resource, org), do: resource |> Ash.Query.filter(org_id == ^org) |> Ash.read!(authorize?: false)
  defp scope(org, id), do: Samen.Scope.new(%{id: id, org_id: org, role: :admin})
  defp work, do: for(queue <- [:automation, :automation_steps], do: Oban.drain_queue(queue: queue, with_recursion: true))
  defp rename!(company, name), do: company |> Ash.Changeset.for_update(:update, %{name: name}, authorize?: false) |> Ash.update!(authorize?: false)

  defp started!(ctx) do
    company = Company |> rows(ctx.org) |> hd()
    {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: ctx.workflow.id, org_id: ctx.org, record_id: company.id}, scope: ctx.owner)
    work()
    [run] = rows(Run, ctx.org)
    {company, run}
  end

  test "it runs to its end: the decision, then the change of the company it is about", ctx do
    {company, run} = started!(ctx)
    assert %{state: :waiting, current_step: "ask"} = run

    assert {:ok, _} = Decide.decide(ctx.owner, run.id, run.step_seq, "yes")
    work()
    assert [%{state: :waiting, current_step: "limit", wait_event: :updated}] = rows(Run, ctx.org)

    # The change of another company is not what it waits for.
    other = Company |> rows(ctx.org) |> Enum.find(&(&1.id != company.id))
    rename!(other, "Somebody else")
    work()
    assert [%{state: :waiting, current_step: "limit"}] = rows(Run, ctx.org)

    rename!(company, company.name <> " (credit limit 25,000)")
    work()
    assert [%{state: :succeeded}] = rows(Run, ctx.org)

    moves = Transition |> Ash.Query.filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false)
    assert Enum.map(moves, & &1.outcome) == ["start", "yes", "ok", "done", "ok"]
    assert Enum.find(moves, &(&1.outcome == "yes")).actor_id == ctx.workflow.owner_id
    assert Enum.find(moves, &(&1.outcome == "done")).cause == :event
  end

  test "prepaid only ends it at once", ctx do
    {_company, run} = started!(ctx)
    assert {:ok, _} = Decide.decide(ctx.owner, run.id, run.step_seq, "no")
    work()
    assert [%{state: :succeeded}] = rows(Run, ctx.org)
  end

  test "it belongs to an active admin, and is there once however often the demo data is laid", ctx do
    Seeds.demo_all(ctx.org)
    assert [%{name: "Credit check for a customer", status: :active, owner_id: owner}] = rows(Workflow, ctx.org)
    assert [%{user_id: ^owner, role: :admin, status: "active"}] = rows(Membership, ctx.org)
  end

  test "in an organisation with an owner it belongs to that owner, and nobody is made up" do
    org = Ecto.UUID.generate()
    :ok = Seeds.run(org)
    user = Samen.Factory.create!(Samen.Scopes.Identity.User, Map.merge(%{org_id: org, handle: "ada", status: "active"}, Samen.Factory.person("Ada", "Lovelace")), authorize?: false)
    Membership |> Ash.Changeset.for_create(:create, %{org_id: org, user_id: user.id, role: :owner, status: "active"}, authorize?: false) |> Ash.create!()
    Seeds.demo_all(org)
    assert [%{owner_id: owner}] = rows(Workflow, org)
    assert owner == user.id
    assert [_only_ada] = rows(Membership, org)
  end
end
