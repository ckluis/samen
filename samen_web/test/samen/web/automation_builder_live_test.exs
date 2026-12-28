defmodule Samen.Web.AutomationBuilderLiveTest do
  @moduledoc """
  The list of workflows (ADR-039 §12, ADR-061 §6) over the test host's `Workflow`: what it shows without a socket, pause and resume, and "Run
  now"; and the writes of `Samen.Web.Automation.Reads`: who becomes the owner, and that a field a workflow may not use is refused
  whoever sends it. The editor has its own tests (`automation_editor_live_test.exs`, `automation_draft_test.exs`).
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Web.Automation.{BuilderLive, Reads}
  alias Samen.WebTest.Automation.Workflow

  # full_name, emails and phones of this resource are vault-routed; display_name is a public text that nobody cleared for use.
  @person_resource_key "Samen.Scopes.Crm.Person"

  setup do
    org_id = Ash.UUID.generate()
    {:ok, org_id: org_id}
  end

  defp mount, do: build_mount(:automation, plane: :tenant)

  defp create_workflow!(org_id, attrs \\ %{}) do
    base = %{
      org_id: org_id,
      name: "wf-#{System.unique_integer([:positive])}",
      status: :active,
      trigger_kind: :manual,
      conditions: [],
      actions: []
    }

    Workflow
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.create!(authorize?: false)
  end

  defp reload!(id) do
    Workflow
    |> Ash.Query.filter(id == ^id)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp mount_socket(org_id) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, mount())
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> BuilderLive.load(org_id)
  end

  defp html(socket), do: render_html(BuilderLive, socket.assigns)

  defp event(socket, name, params) do
    {:noreply, socket} = BuilderLive.handle_event(name, params, socket)
    socket
  end

  # ---------------------------------------------------------------------------

  test "renders the workflow list with NO connected socket (ADR-042 Class B)", %{org_id: org_id} do
    wf = create_workflow!(org_id, %{name: "escalate-stale-deals"})

    html = render_live(BuilderLive, mount(), [org_id])

    assert html =~ wf.name
    assert html =~ "manual"
    # No phx-click was fired; the content is already present on the dead render.
    assert html =~ ~s(href="/automation/edit/#{wf.id}?org=#{org_id}")
    assert html =~ ~s(href="/automation/new?org=#{org_id}")
  end

  describe "a field a workflow may not use" do
    test "is not offered, and the fields it may use are" do
      offered = Reads.eligible_attributes(@person_resource_key)
      assert "company_id" in offered
      for name <- ["full_name", "emails", "phones", "display_name", "job_title"], do: refute(name in offered)
      assert Reads.eligible_attributes("Not.A.Real.Module") == []
    end

    test "is refused at the save in a condition and in the text of an action, and one it may use is stored", %{org_id: org_id} do
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})
      {_person, scope} = person_socket(org_id)
      before = reload!(wf.id).steps
      condition = fn name -> %{conditions: [%{"attribute" => name, "op" => "eq", "values" => ["x"]}]} end

      for attrs <- [condition.("full_name"), %{actions: [%{"kind" => "notify", "body" => "hi {{subject.emails}}"}]}] do
        assert {:error, message} = Reads.update_workflow(mount(), scope, wf.id, attrs)
        assert message =~ "refused"
      end

      assert %{conditions: [], steps: ^before} = reload!(wf.id)
      assert {:ok, _} = Reads.update_workflow(mount(), scope, wf.id, condition.("company_id"))
      assert [%{"attribute" => "company_id"}] = reload!(wf.id).conditions
    end
  end

  # -- pause/resume (the tenant switch, not the operator kill-switch) ------------

  test "pause/resume writes the SAME status column T39/T42 read — a direct resource read confirms it" do
    org_id = Ash.UUID.generate()
    wf = create_workflow!(org_id, %{status: :active})

    socket = mount_socket(org_id)
    assert reload!(wf.id).status == :active

    socket = event(socket, "toggle_pause", %{"id" => to_string(wf.id)})
    assert reload!(wf.id).status == :paused
    assert html(socket) =~ "Resume"

    socket = event(socket, "toggle_pause", %{"id" => to_string(wf.id)})
    assert reload!(wf.id).status == :active
    assert html(socket) =~ "Pause"

    # Pause/resume never touches the OPERATOR kill-switch columns.
    reloaded = reload!(wf.id)
    assert is_nil(reloaded.disabled_by_operator_at)
    assert is_nil(reloaded.disabled_reason)
  end

  # -- the owner, the schedule and activation -------------------------------------

  describe "a workflow" do
    # A signed-in person's id is a uuid; the synthetic actor of `mount_socket/1` has none.
    defp person_socket(org_id) do
      person = Ash.UUID.generate()
      scope = %Samen.Scope{actor: %{id: person, org_id: org_id, role: :admin, kind: :tenant, plane: :tenant}}
      {person, scope}
    end

    test "shows how many steps it has", %{org_id: org_id} do
      step = fn key, to -> %{"key" => key, "kind" => "actions", "title" => nil, "config" => %{"actions" => []}, "outcomes" => [%{"key" => "ok", "label" => nil, "to" => to}, %{"key" => "failed", "label" => nil, "to" => "end_failed"}]} end
      Samen.WebTest.AutomationRuns.workflow!(org_id, nil, [step.("a", "b"), step.("b", "c"), step.("c", "end")])
      assert html(mount_socket(org_id)) =~ ~s(<td class="wf-steps-count">3</td>)
    end

    test "it is owned by the person who creates it, and an owner it already has is kept", %{org_id: org_id} do
      {person, scope} = person_socket(org_id)
      {:ok, wf} = Reads.create_workflow(mount(), scope, %{name: "mine", trigger_kind: :manual})
      assert reload!(wf.id).owner_id == person

      {_other, other_scope} = person_socket(org_id)
      assert {:ok, _} = Reads.update_workflow(mount(), other_scope, wf.id, %{name: "renamed"})
      assert reload!(wf.id).owner_id == person
    end

    test "a stored workflow without an owner gets the person who saves or activates it, not the one who pauses it", %{org_id: org_id} do
      {person, scope} = person_socket(org_id)
      [saved, activated, paused] = [create_workflow!(org_id), create_workflow!(org_id, %{status: :paused}), create_workflow!(org_id)]

      {:ok, _} = Reads.update_workflow(mount(), scope, saved.id, %{name: "x"})
      {:ok, _} = Reads.toggle_pause(mount(), scope, activated.id)
      {:ok, _} = Reads.toggle_pause(mount(), scope, paused.id)

      assert reload!(saved.id).owner_id == person
      assert reload!(activated.id).owner_id == person
      assert reload!(paused.id).owner_id == nil
    end

    test "a new workflow is a draft that offers Activate, and activating makes it active", %{org_id: org_id} do
      wf = create_workflow!(org_id, %{status: :draft})
      socket = mount_socket(org_id)
      assert html(socket) =~ "Activate"

      socket = event(socket, "toggle_pause", %{"id" => to_string(wf.id)})
      assert reload!(wf.id).status == :active
      refute html(socket) =~ "Activate"
    end
  end

  # -- manual "Run now" ------------------------------------------------------------

  test "\"Run now\" enqueues through Samen.Automation.trigger_manual/2 (the same dispatch pipeline)" do
    org_id = Ash.UUID.generate()
    wf = create_workflow!(org_id, %{trigger_kind: :manual, status: :active})

    socket = mount_socket(org_id)
    socket = event(socket, "run_now", %{"id" => to_string(wf.id)})

    assert socket.assigns.run_error == nil
    assert socket.assigns.run_ok =~ "Run enqueued"
    assert html(socket) =~ "Run enqueued"
  end

  test "\"Run now\" on a workflow that would not run says why and enqueues nothing; an active one runs", %{org_id: org_id} do
    draft = create_workflow!(org_id, %{status: :draft})
    paused = create_workflow!(org_id, %{status: :paused})
    stopped = create_workflow!(org_id)

    stopped
    |> Ash.Changeset.for_update(:operator_kill, %{reason: :operator}, authorize?: false)
    |> Ash.update!(authorize?: false)

    for {wf, reason} <- [{draft, "Activate it"}, {paused, "Resume it"}, {stopped, "operator"}] do
      socket = event(mount_socket(org_id), "run_now", %{"id" => to_string(wf.id)})
      assert socket.assigns.run_ok == nil
      assert socket.assigns.run_error =~ reason
    end

    active = create_workflow!(org_id)
    assert event(mount_socket(org_id), "run_now", %{"id" => to_string(active.id)}).assigns.run_ok =~ "Run enqueued"
  end

  test "a start on a record is the acting person's: their organisation's record runs, another's is not there", %{org_id: org_id} do
    person = Module.concat([@person_resource_key])
    scope = fn org -> Samen.Scope.new(%{id: Ash.UUID.generate(), org_id: org, role: :admin}) end
    record = fn org -> person |> Ash.Changeset.for_create(:create, %{org_id: org, display_name: "A. Person"}, authorize?: false) |> Ash.create!() end
    wf = create_workflow!(org_id, %{resource_key: @person_resource_key, status: :active})
    own = record.(org_id)

    assert {:ok, %{enqueued: true}} = Reads.run_on(mount(), scope.(org_id), wf, own.id)
    assert {:error, :record_not_found} = Reads.run_on(mount(), scope.(org_id), wf, record.(Ash.UUID.generate()).id)
    assert {:error, :workflow_not_found} = Reads.run_on(mount(), scope.(Ash.UUID.generate()), wf, own.id)
    assert {:error, :paused} = Reads.run_on(mount(), scope.(org_id), %{wf | status: :paused}, own.id)
    assert {:error, :operator_stopped} = Reads.run_on(mount(), scope.(org_id), %{wf | disabled_by_operator_at: DateTime.utc_now()}, own.id)
  end

  test "\"Run now\" fails HONESTLY (not silently) when the target workflow_module is unwired" do
    org_id = Ash.UUID.generate()
    wf = create_workflow!(org_id)

    # `Samen.Automation.trigger_manual/2` fails CLOSED (`{:error, :no_automation_module}`)
    # when no workflow module is reachable — never a silent no-op (the fail-honest
    # adapter contract). `Reads.run_now/3` always supplies one derived from the
    # mount, so this exercises the underlying kernel contract directly, the same
    # guarantee `run_now/3` rides.
    assert Samen.Automation.trigger_manual(%{workflow_id: wf.id, org_id: org_id}, workflow_module: nil, repo: nil) ==
             {:error, :no_automation_module}
  end

  # -- host adoption (≈0 LOC macro mount) -----------------------------------------

  test "the macro-mounted route resolves to THIS module (no per-host copy)" do
    assert {"/automation", BuilderLive} in Samen.Web.Router.__routes__(:automation, "/automation")
  end
end
