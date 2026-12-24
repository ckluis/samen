defmodule Samen.Web.AutomationDecideTest do
  @moduledoc """
  A decision in a workflow, taken with the scope a page writes with (`Samen.Web.TenantActor.write_scope/3`, ADR-061 §6): real logins and
  real memberships. The operator plane sees a tenant's pages and decides nothing there; the suspended member decides nothing either;
  the control of each is the admin, who decides on the same run.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Automation.{Decide, Definition, Engine}
  alias Samen.Web.Automation.BuilderLive
  alias Samen.Web.TenantActor
  alias Samen.WebTest.Automation.{Run, Transition, Workflow}
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  setup do
    before = Application.get_env(:samen_core, Samen.Automation)
    Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, run_module: Run, transition_module: Transition, repo: Samen.WebTest.Repo)
    on_exit(fn -> if before, do: Application.put_env(:samen_core, Samen.Automation, before), else: Application.delete_env(:samen_core, Samen.Automation) end)

    ctx = H.setup_accounts()
    pages = for role <- [:viewer, :member, :admin, :owner], into: %{}, do: {role, page(ctx, role)}
    owner_id = pages.owner.assigns.acting_scope.actor.id

    steps = [
      %{"key" => "ask", "kind" => "person", "title" => nil, "config" => %{"role" => "admin"}, "outcomes" => [%{"key" => "yes", "label" => nil, "to" => "end"}]}
    ]

    wf =
      Workflow
      |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, owner_id: owner_id, name: "ask", status: :active, trigger_kind: :manual, steps: steps}, authorize?: false)
      |> Ash.create!()

    args = Definition.put_pin(%{"org_id" => ctx.org_id, "workflow_id" => wf.id, "event_id" => Ash.UUID.generate(), "trigger_kind" => "manual", "subject_ref" => "samen:workflow:#{wf.id}:manual"}, wf)
    assert :ok = Engine.start(args, %Oban.Job{attempt: 1, max_attempts: 3})
    assert %{state: :waiting, assignee_role: :admin} = run = run(wf)
    Map.merge(ctx, %{wf: wf, run: run, pages: pages})
  end

  defp page(ctx, role), do: H.params(BuilderLive, H.live_socket(H.log_in(Map.fetch!(ctx, role)), BuilderLive, "/automation", ctx.org_id), %{})
  defp run(wf), do: Run |> Ash.Query.filter(workflow_id == ^wf.id) |> Ash.read_one!(authorize?: false)

  defp decide(ctx, role, mount \\ & &1) do
    assigns = ctx.pages[role].assigns
    acting_scope = assigns.acting_scope
    Decide.decide(TenantActor.write_scope(mount.(assigns.samen_mount), ctx.org_id, acting_scope), ctx.run.id, ctx.run.step_seq, "yes")
  end

  defp waits_then_the_admin_decides!(ctx) do
    assert %{state: :waiting} = run(ctx.wf)
    assert {:ok, :decided} = decide(ctx, :admin)
    assert %{state: :succeeded} = run(ctx.wf)
  end

  test "a viewer and a member are refused, an admin decides", ctx do
    for role <- [:viewer, :member], do: assert({:error, :forbidden} = decide(ctx, role))
    waits_then_the_admin_decides!(ctx)
  end

  test "the operator plane is refused, also with the page of an admin", ctx do
    operator = fn mount -> %{mount | plane: %{mount.plane | kind: :operator}} end
    for role <- [:admin, :owner], do: assert({:error, :forbidden} = decide(ctx, role, operator))
    waits_then_the_admin_decides!(ctx)
  end

  test "an owner who was suspended while the page was open is refused", ctx do
    SpineAccounts.suspend!(ctx.owner, ctx.org_id)
    assert {:error, :forbidden} = decide(ctx, :owner)
    waits_then_the_admin_decides!(ctx)
  end

  test "an admin who was made a member while the page was open is refused, and decides once they are an admin again", ctx do
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
    assert {:error, :forbidden} = decide(ctx, :admin)
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
    waits_then_the_admin_decides!(ctx)
  end
end
