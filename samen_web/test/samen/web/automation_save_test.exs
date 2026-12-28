defmodule Samen.Web.AutomationSaveTest do
  @moduledoc """
  A save from the workflow editor against the stored row (ADR-061 §6): every action kind is built, changed and stored, the
  second of two people is told and changes nothing, and a run under way keeps the steps it began with.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.Automation.{Draft, Problems, Reads}
  alias Samen.WebTest.Automation.Workflow
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.{RoleHarness, SpineAccounts}

  @person "Samen.Scopes.Crm.Person"

  setup do
    org_id = Ash.UUID.generate()
    {:ok, org_id: org_id, mount: build_mount(:automation), scope: scope(org_id, :admin)}
  end

  defp scope(org_id, role, id \\ Ash.UUID.generate()), do: Samen.Scope.new(%{id: id, org_id: org_id, role: role, kind: :tenant, plane: :tenant})

  defp stored(id), do: Ash.get!(Workflow, id, authorize?: false)
  defp save(ctx, draft, %{state: :new} = opened), do: Reads.save(ctx.mount, ctx.scope, nil, Draft.attrs(draft, opened), nil)
  defp save(ctx, id, draft, opened, version \\ nil), do: Reads.save(ctx.mount, ctx.scope, id, Draft.attrs(draft, opened), version || opened.version)
  defp done({:ok, draft}), do: draft

  defp steps(titles) do
    for {title, at} <- Enum.with_index(titles, 1) do
      to = if at == length(titles), do: "end", else: "s#{at + 1}"
      %{"key" => "s#{at}", "kind" => "actions", "title" => title, "config" => %{"actions" => []}, "outcomes" => [R.out("ok", to), R.out("failed", "end_failed")]}
    end
  end

  defp titled(draft, title), do: put_in(draft, ["steps", Access.at(0), "title"], title)

  test "every action kind an author can choose is saved from its form, and saved again unchanged writes nothing", ctx do
    id = Ash.UUID.generate()

    filled = %{
      "notify" => %{},
      "send_email" => %{"template_key" => "t"},
      "webhook" => %{"url" => " https://hooks.example.com/in?key=s3cret ", "include" => "company_id, id", "recipient" => "nobody"},
      "add_tag" => %{"tag" => "late"},
      "assign_owner" => %{"user_id" => id},
      "enqueue_reminder" => %{"offset_minutes" => "60", "note" => "call"},
      "mutate_record" => %{"mode" => "update", "attrs" => "status=open\nnote=a=b"},
      "search_records" => %{"query" => "acme", "limit" => "3"},
      "fetch_record" => %{"resource" => @person, "id" => id},
      "assign_record_owner" => %{"resource" => @person, "id" => id, "user_id" => id}
    }

    assert Enum.sort(Map.keys(filled)) == Enum.sort(Samen.Automation.Action.offered_kinds())
    {draft, opened} = Draft.open(nil)

    for {kind, typed} <- filled do
      draft = done(Draft.add_row(draft, "s1", "actions"))
      params = %{"name" => kind, "trigger_kind" => "manual", "resource_key" => @person, "steps" => %{"0" => %{"key" => "s1", "kind" => "actions", "actions" => %{"0" => Map.put(typed, "kind", kind)}}}}
      draft = Draft.from_params(draft, params)
      assert Problems.of(draft, opened, ctx.org_id) == []
      {:ok, %{id: id}} = save(ctx, draft, opened)
      assert [%{"config" => %{"actions" => [%{"kind" => ^kind} = action]}}] = stored(id).steps

      case kind do
        "webhook" -> assert action == %{"kind" => "webhook", "url" => "https://hooks.example.com/in?key=s3cret", "include" => ["company_id", "id"]}
        "enqueue_reminder" -> assert action["offset_minutes"] == 60
        "mutate_record" -> assert action["attrs"] == %{"status" => "open", "note" => "a=b"}
        _other -> :ok
      end

      {again, opened} = Draft.open(stored(id))
      assert Draft.attrs(again, opened) == %{}
    end
  end

  test "the form of a notice shows how it is sent, and changes that alone" do
    alias Samen.Web.Automation.ActionForm
    by_email = %{"kind" => "notify", "recipient" => "org", "event_type" => "escalation_step", "channel" => "email"}
    assert %{"channel" => "email"} = shown = ActionForm.shown(by_email)
    assert ActionForm.kept(by_email) == []
    assert ActionForm.merge(by_email, shown) == by_email
    assert ActionForm.merge(by_email, %{shown | "channel" => "in_app"}) == %{by_email | "channel" => "in_app"}
    # One stored without the setting is shown as what it does, and is not rewritten.
    plain = Map.delete(by_email, "channel")
    assert %{"channel" => "in_app"} = shown = ActionForm.shown(plain)
    assert ActionForm.merge(plain, shown) == plain
  end

  test "a stored escalation opens as a wait and a notice, and is saved as them; one typed into a step is refused where it stands", ctx do
    assert Reads.action_kinds() == Samen.Automation.Action.kinds() -- ["escalate"]
    list = [%{"kind" => "add_tag", "tag" => "late"}, %{"kind" => "escalate", "deadline_minutes" => 90}]
    {:ok, held} = Samen.Automation.Steps.from_actions(list)
    workflow = Workflow |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, owner_id: ctx.scope.actor.id, name: "late", trigger_kind: :manual, resource_key: @person, actions: list}, authorize?: false) |> Ash.create!()
    # As the release before the wait and the notice stored it.
    Samen.WebTest.Repo.query!("UPDATE wwa_workflow SET wwa_steps = $1 WHERE wwa_id = $2", [[held], Ecto.UUID.dump!(workflow.id)])

    {draft, opened} = Draft.open(stored(workflow.id))
    assert Enum.map(draft["steps"], & &1["kind"]) == ["actions", "wait", "actions"]
    assert Problems.of(draft, opened, ctx.org_id) == []
    {:ok, %{id: id}} = save(ctx, workflow.id, titled(draft, "Mark it"), opened)
    assert [%{"title" => "Mark it"}, %{"kind" => "wait", "config" => %{"minutes" => 90}}, %{"title" => "Escalation"}] = stored(id).steps

    {blank, new} = Draft.open(nil)
    typed = %{"name" => "x", "trigger_kind" => "manual", "resource_key" => @person, "steps" => %{"0" => %{"key" => "s1", "kind" => "actions", "actions" => %{"0" => %{"kind" => "escalate", "deadline_minutes" => "30"}}}}}
    assert [%{step: "s1", message: "An escalation is a wait and a notice." <> _}] = Problems.of(Draft.from_params(done(Draft.add_row(blank, "s1", "actions")), typed), new, ctx.org_id)
  end

  test "a list of actions opens as a step, and saved with one more step is a workflow of two", ctx do
    webhook = %{"kind" => "webhook", "url" => "https://hooks.example.com/in?key=s3cret", "include" => []}
    workflow = R.workflow!(ctx.org_id, nil, nil, %{actions: [webhook]}) |> Map.fetch!(:id) |> stored()
    {draft, opened} = Draft.open(workflow)
    {:ok, draft, key} = Draft.add_step(draft, "s1", "ok")
    assert {:ok, saved} = save(ctx, workflow.id, draft, opened)
    assert [%{"key" => "s1", "config" => %{"actions" => [^webhook]}}, %{"key" => ^key}] = saved.steps
    # A workflow nobody owned belongs to the person who changed it.
    assert stored(workflow.id).owner_id == ctx.scope.actor.id
  end

  test "of two people the second is told, and stores theirs over it only when they say so", ctx do
    %{id: id} = R.workflow!(ctx.org_id, ctx.scope.actor.id, steps(["one", "two"]))
    {draft, opened} = Draft.open(stored(id))
    assert {:ok, first} = save(ctx, id, titled(draft, "first"), opened)

    assert {:error, :changed} = save(ctx, id, titled(draft, "second"), opened)
    assert [%{"title" => "first"}, _] = stored(id).steps

    {_draft, theirs} = Draft.open(first)
    assert [{:step, :changed, %{"title" => "first"}}] = Draft.differences(opened, theirs)
    assert {:ok, _} = save(ctx, id, titled(draft, "second"), opened, theirs.version)
    assert [%{"title" => "second"}, _] = stored(id).steps
    assert {:error, :changed} = save(ctx, id, titled(draft, "third"), opened, theirs.version)
  end

  test "a refused save says why, and one of a workflow that is gone or of another organisation is not found", ctx do
    %{id: id} = R.workflow!(ctx.org_id, ctx.scope.actor.id, steps(["one"]))
    {draft, opened} = Draft.open(stored(id))
    assert {:error, message} = save(ctx, id, %{draft | "trigger_kind" => "schedule", "schedule_cron" => "nightly"}, opened)
    assert message =~ "is not a schedule"

    stranger = %{ctx | scope: scope(Ash.UUID.generate(), :admin)}
    assert {:error, :not_found} = save(stranger, id, titled(draft, "x"), opened)
    assert {:error, refusal} = save(%{ctx | scope: scope(ctx.org_id, :member)}, id, titled(draft, "x"), opened)
    assert is_binary(refusal)
    assert [%{"title" => "one"}] = stored(id).steps

    Ash.destroy!(stored(id), authorize?: false)
    assert {:error, :not_found} = save(ctx, id, titled(draft, "x"), opened)
  end

  test "a run that waits is counted, and goes on as the workflow was when it began", ctx do
    R.wire!()
    wait = %{"key" => "w", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 5}, "outcomes" => [R.out("done", "end")]}
    # Without an active owner a run ends at once, so the owner is a real member.
    accounts = RoleHarness.setup_accounts()
    owner_id = SpineAccounts.user_id(accounts.owner, accounts.org_id)
    workflow = R.workflow!(accounts.org_id, owner_id, [wait], %{resource_key: @person})
    assert {:ok, 0} = Reads.open_runs(workflow.id)
    run = R.start!(workflow, R.person!(accounts.org_id))
    assert run.state == :waiting
    assert {:ok, 1} = Reads.open_runs(workflow.id)

    ctx = %{ctx | scope: scope(accounts.org_id, :owner, owner_id)}
    {draft, opened} = Draft.open(stored(workflow.id))
    assert {:ok, _} = save(ctx, workflow.id, put_in(draft, ["steps", Access.at(0), "amount"], "9"), opened)
    assert [%{"config" => %{"minutes" => 9}}] = stored(workflow.id).steps
    assert %{state: :waiting, current_step: "w", definition: definition} = R.now(run)
    assert [%{"config" => %{"minutes" => 5}}] = definition["steps"]
  end

  test "the fields offered for a wait are dates a workflow may use, and no other" do
    dates = Reads.date_attributes(@person)
    assert "updated_at" in dates and "inserted_at" in dates
    for name <- ["company_id", "full_name", "emails"], do: refute(name in dates)
    assert Reads.date_attributes("Not.A.Module") == []
  end
end
