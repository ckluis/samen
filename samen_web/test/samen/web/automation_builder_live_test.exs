defmodule Samen.WebTest.PageSomeone do
  @moduledoc "An action kind of the test host."
  @behaviour Samen.Automation.Action
  @impl true
  def kind, do: :page_someone
  @impl true
  def validate(%{"level" => level}, _resource_key), do: {:ok, %{"level" => level}}
  def validate(_config, _resource_key), do: {:error, :invalid_level}
  @impl true
  def run(_config, _ctx), do: {:error, :not_implemented}
end

defmodule Samen.Web.AutomationBuilderLiveTest do
  @moduledoc """
  T118 (ADR-039 §12 done-criterion 4 UI half) — the TENANT-plane automation
  (workflow) builder LiveView, over the samen_web test host's direct
  `Samen.WebTest.Automation.Workflow` mount (`test/support/automation.ex`, the SAME
  fixture T42's `operator_automation_health_test.exs` reads).

    * **Render + JS-off (ADR-042 Class B)** — the disconnected `render_live` helper
      never wires a socket; the workflow list renders real content from it.
    * **End-to-end authoring** — create → add condition → add action → appears in
      the list, all through the real governed `Workflow` actions (no simulated
      write).
    * **INV-1 eligible-fields-only** — the condition-key `<select>` for a resource
      with a vault (`:token`) attribute NEVER offers it; a non-PII attribute of the
      SAME resource IS offered (the positive control — an anti-tautology pairing).
      A SEPARATE red-path test forges a non-eligible attribute directly into
      `handle_event`, bypassing the picker entirely, and asserts the kernel refuses
      the write anyway (`Samen.Automation.NonPiiPredicates`, not a UI-only filter).
    * **Pause/resume** — writes the SAME `status` column T39/T42 read, asserted via
      a direct resource read, not just UI state.
    * **Manual "Run now"** — enqueues through `Samen.Automation.trigger_manual/2`.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Web.Automation.{BuilderLive, Reads}
  alias Samen.WebTest.Automation.Workflow

  # The full-fidelity vault case (ADR-039's NonPiiPredicates precedent target):
  # full_name/emails/phones are vault-routed (`:token`); display_name/job_title are
  # plain public strings WITHOUT a non_pii! clearance (`:plaintext_pii`, refused
  # too); company_id/id/timestamps are bounded structural scalars (ELIGIBLE by
  # construction) — the eligible/ineligible pairing this suite proves.
  @person_resource_key "Samen.WebTest.Crm.Person"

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
    assert html =~ ~s(phx-click="edit_workflow")
    assert html =~ ~s(phx-click="new_workflow")
  end

  test "end-to-end authoring: create -> add condition -> add action -> appears in list" do
    org_id = Ash.UUID.generate()
    socket = mount_socket(org_id)

    socket = event(socket, "new_workflow", %{})
    assert html(socket) =~ ~s(id="workflow-form")

    socket =
      event(socket, "save_workflow", %{
        "workflow" => %{
          "name" => "escalate open deals",
          "trigger_kind" => "resource_event",
          "resource_key" => @person_resource_key,
          "event" => "updated",
          "schedule_cron" => ""
        }
      })

    refute html(socket) =~ "Could not save"
    wf = socket.assigns.edit_workflow
    assert wf != :new
    assert wf.name == "escalate open deals"
    assert wf.resource_key == @person_resource_key

    # A non-PII, eligible attribute is offered and acceptable as a condition key.
    socket = event(socket, "add_condition", %{"condition" => %{"attribute" => "company_id", "op" => "eq", "values" => "Acme"}})
    assert socket.assigns.cond_error == nil
    assert [%{"attribute" => "company_id"}] = socket.assigns.edit_workflow.conditions

    socket =
      event(socket, "add_action", %{
        "action" => %{"kind" => "notify", "recipient" => "owner", "event_type" => "workflow.fired", "template_key" => "workflow_notify"}
      })

    assert socket.assigns.action_error == nil
    assert [%{"kind" => "notify"}] = socket.assigns.edit_workflow.actions

    # The saved-and-composed workflow shows up in the list, real rows, real write.
    list_html = render_live(BuilderLive, mount(), [org_id])
    assert list_html =~ "escalate open deals"

    reloaded = reload!(wf.id)
    assert reloaded.conditions == [%{"attribute" => "company_id", "op" => "eq", "values" => ["Acme"]}]
    assert [%{"kind" => "notify"}] = reloaded.actions
  end

  # -- INV-1: eligible-fields-only (the masking/eligibility proof) ---------------

  describe "INV-1 — condition-key picker offers ONLY condition-eligible attributes" do
    test "GREEN control: a legal structural-scalar attribute (company_id) IS offered" do
      org_id = Ash.UUID.generate()
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})

      socket = mount_socket(org_id) |> event("edit_workflow", %{"id" => to_string(wf.id)})

      # Bounded structural scalars (uuid FK / id / timestamps) are eligible by
      # construction — no clearance needed (Samen.Cdc.Projection.classify_columns/2).
      assert "company_id" in socket.assigns.eligible_attrs

      rendered = html(socket)
      assert rendered =~ ~s(value="company_id")
    end

    test "RED: a vault-routed attribute (full_name/emails/phones) is NEVER offered as a selectable condition key" do
      org_id = Ash.UUID.generate()
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})

      socket = mount_socket(org_id) |> event("edit_workflow", %{"id" => to_string(wf.id)})

      refute "full_name" in socket.assigns.eligible_attrs
      refute "emails" in socket.assigns.eligible_attrs
      refute "phones" in socket.assigns.eligible_attrs
      # Bonus finding: a freeform string WITHOUT a two-reviewer non_pii! clearance
      # default-denies too (`:plaintext_pii`), not just vault (`:token`) columns —
      # display_name/job_title are plain public strings but still refused.
      refute "display_name" in socket.assigns.eligible_attrs
      refute "job_title" in socket.assigns.eligible_attrs

      rendered = html(socket)
      # Attempt to find it in the rendered picker <option> values — and fail.
      refute rendered =~ ~s(value="full_name")
      refute rendered =~ ~s(value="emails")
      refute rendered =~ ~s(value="phones")
      # Anti-tautology: the scan itself is capable of finding a present value —
      # the GREEN control test above proves "company_id" DOES match.
    end

    test "RED PATH (write-time, bypassing the picker entirely): forging a vault attribute directly into handle_event is REFUSED" do
      org_id = Ash.UUID.generate()
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})

      socket = mount_socket(org_id) |> event("edit_workflow", %{"id" => to_string(wf.id)})

      # Bypass the <select> entirely — simulate a hostile client posting a raw
      # form payload keyed on the vault attribute.
      socket = event(socket, "add_condition", %{"condition" => %{"attribute" => "full_name", "op" => "eq", "values" => "x"}})

      assert socket.assigns.cond_error =~ "refused"
      assert socket.assigns.cond_error =~ "full_name" or socket.assigns.cond_error =~ "non-PII"

      # Nothing persisted — the kernel oracle refused it, not a UI-only filter.
      reloaded = reload!(wf.id)
      assert reloaded.conditions == []
    end

    test "RED PATH — action-interpolation gate also refuses a non-eligible {{subject.<attr>}} reference" do
      org_id = Ash.UUID.generate()
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})
      scope = %Samen.Scope{actor: %{id: "t", org_id: org_id, role: :admin, kind: :tenant, plane: :tenant}}

      assert {:error, message} =
               Samen.Web.Automation.Reads.add_action(mount(), scope, wf.id, %{
                 "kind" => "notify",
                 "body" => "hi {{subject.emails}}"
               })

      assert message =~ "refused"
      assert reload!(wf.id).actions == []
    end

    test "an action its own module refuses is not saved and the page says which and why; a complete one is saved" do
      org_id = Ash.UUID.generate()
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})
      socket = mount_socket(org_id) |> event("edit_workflow", %{"id" => to_string(wf.id)})

      refused = event(socket, "add_action", %{"action" => %{"kind" => "webhook"}})
      assert html(refused) =~ "action 1 (webhook) is refused: invalid_url"
      assert reload!(wf.id).actions == []

      event(socket, "add_action", %{"action" => %{"kind" => "notify"}})
      assert [%{"kind" => "notify"}] = reload!(wf.id).actions
    end

    test "an UNRESOLVABLE resource_key yields NO eligible attributes (default-deny, never a crash)" do
      org_id = Ash.UUID.generate()
      wf = create_workflow!(org_id, %{resource_key: "Not.A.Real.Module"})

      socket = mount_socket(org_id) |> event("edit_workflow", %{"id" => to_string(wf.id)})
      assert socket.assigns.eligible_attrs == []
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

  describe "a workflow authored in the editor can run" do
    # A signed-in person's id is a uuid; the synthetic actor of `mount_socket/1` has none.
    defp person_socket(org_id) do
      person = Ash.UUID.generate()
      scope = %Samen.Scope{actor: %{id: person, org_id: org_id, role: :admin, kind: :tenant, plane: :tenant}}
      {person, scope}
    end

    test "of several steps shows how many it has and offers no list to edit; one of a single step does", %{org_id: org_id} do
      notify = %{"kind" => "notify"}
      step = fn key, to -> %{"key" => key, "kind" => "actions", "title" => nil, "config" => %{"actions" => [notify]}, "outcomes" => [%{"key" => "ok", "label" => nil, "to" => to}, %{"key" => "failed", "label" => nil, "to" => "end_failed"}]} end
      {_person, scope} = person_socket(org_id)
      [several, single] = for _ <- 1..2, do: create_workflow!(org_id)
      {:ok, _} = Reads.update_workflow(mount(), scope, several.id, %{steps: [step.("a", "b"), step.("b", "end")]})
      {:ok, _} = Reads.update_workflow(mount(), scope, single.id, %{steps: [step.("a", "end")]})

      socket = mount_socket(org_id)
      assert html(socket) =~ "2 steps"
      page = socket |> event("edit_workflow", %{"id" => to_string(several.id)}) |> html()
      assert page =~ "workflow-steps-note"
      refute page =~ "action-form" or page =~ "workflow-actions"
      assert {:error, _} = Reads.add_action(mount(), scope, several.id, notify)
      assert length(reload!(several.id).steps) == 2

      page = socket |> event("edit_workflow", %{"id" => to_string(single.id)}) |> html()
      assert page =~ "action-form" and page =~ "workflow-actions"
      refute page =~ "workflow-steps-note"
      assert {:ok, _} = Reads.add_action(mount(), scope, single.id, notify)
      assert [%{"key" => "a", "config" => %{"actions" => [_, _]}}] = reload!(single.id).steps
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

    test "a schedule gets its next time when it is saved; one that cannot be read is refused on the page", %{org_id: org_id} do
      params = %{"name" => "nightly", "trigger_kind" => "schedule", "resource_key" => "", "event" => "", "schedule_cron" => "0 3 * * *"}
      socket = mount_socket(org_id) |> event("new_workflow", %{}) |> event("save_workflow", %{"workflow" => params})
      assert %{hour: 3, minute: 0} = reload!(socket.assigns.edit_workflow.id).next_fire_at

      refused = mount_socket(org_id) |> event("new_workflow", %{}) |> event("save_workflow", %{"workflow" => %{params | "schedule_cron" => "nightly"}})
      assert html(refused) =~ "is not a schedule"
      assert refused.assigns.edit_workflow == :new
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

  # -- each action kind has its own fields -----------------------------------------

  describe "the action form" do
    defp editing(org_id) do
      wf = create_workflow!(org_id, %{resource_key: @person_resource_key})
      {wf, mount_socket(org_id) |> event("edit_workflow", %{"id" => to_string(wf.id)})}
    end

    defp add(socket, params), do: event(socket, "add_action", %{"action" => params})

    test "choosing a kind shows that kind's fields and no others", %{org_id: org_id} do
      {_wf, socket} = editing(org_id)
      assert html(socket) =~ ~s(name="action[event_type]")

      webhook = event(socket, "change_action", %{"action" => %{"kind" => "webhook"}})
      assert html(webhook) =~ ~s(name="action[url]")
      refute html(webhook) =~ ~s(name="action[event_type]")

      email = event(webhook, "change_action", %{"action" => %{"kind" => "send_email", "url" => "https://a.example/x"}})
      assert html(email) =~ ~s(name="action[to]")
      assert html(email) =~ ~s(name="action[template_key]")
      refute html(email) =~ ~s(name="action[url]")
    end

    test "a webhook and an email action are saved with their own settings and nothing else", %{org_id: org_id} do
      {wf, socket} = editing(org_id)

      socket =
        socket
        |> add(%{"kind" => "webhook", "url" => " https://hooks.example.com/in?key=s3cret ", "include" => "company_id, id", "recipient" => "owner"})
        |> add(%{"kind" => "send_email", "to" => "", "template_key" => "welcome"})

      assert socket.assigns.action_error == nil

      assert reload!(wf.id).actions == [
               %{"kind" => "webhook", "url" => "https://hooks.example.com/in?key=s3cret", "include" => ["company_id", "id"]},
               %{"kind" => "send_email", "to" => "owner", "template_key" => "welcome"}
             ]

      # The address may carry a credential: the list shows its host only.
      page = html(socket)
      assert page =~ "hooks.example.com"
      refute page =~ "s3cret"
      assert page =~ "welcome"
    end

    test "every kind of the registry can be saved from its form", %{org_id: org_id} do
      id = Ash.UUID.generate()

      filled = %{
        "notify" => %{},
        "send_email" => %{"template_key" => "t"},
        "webhook" => %{"url" => "https://hooks.example.com/in"},
        "add_tag" => %{"tag" => "late"},
        "assign_owner" => %{"user_id" => id},
        "enqueue_reminder" => %{"offset_minutes" => "60", "note" => "call"},
        "escalate" => %{"deadline_minutes" => "30"},
        "mutate_record" => %{"mode" => "update", "attrs" => "status=open\nnote=a=b"},
        "search_records" => %{"query" => "acme", "limit" => "3"},
        "fetch_record" => %{"resource" => @person_resource_key, "id" => id},
        "assign_record_owner" => %{"resource" => @person_resource_key, "id" => id, "user_id" => id}
      }

      assert Enum.sort(Map.keys(filled)) == Enum.sort(Samen.Automation.Action.kinds())

      for {kind, params} <- filled do
        {wf, socket} = editing(org_id)
        saved = add(socket, Map.put(params, "kind", kind))
        assert saved.assigns.action_error == nil, "#{kind}: #{saved.assigns.action_error}"
        assert [%{"kind" => ^kind} = action] = reload!(wf.id).actions
        if kind == "enqueue_reminder", do: assert(action["offset_minutes"] == 60)
        if kind == "mutate_record", do: assert(action["attrs"] == %{"status" => "open", "note" => "a=b"})
      end
    end

    test "a value the action cannot use is refused and what was typed stays in the form", %{org_id: org_id} do
      {wf, socket} = editing(org_id)
      refused = add(socket, %{"kind" => "enqueue_reminder", "offset_minutes" => "soon"})
      assert html(refused) =~ "action 1 (enqueue_reminder) is refused: invalid_offset_minutes"
      assert html(refused) =~ ~s(value="soon")

      assert html(add(socket, %{"kind" => "mutate_record", "mode" => "update", "attrs" => "no equals sign"})) =~ "invalid_attrs"
      assert reload!(wf.id).actions == []
    end

    test "a kind the app registered itself takes its settings as lines", %{org_id: org_id} do
      previous = Application.get_env(:samen_core, Samen.Automation.Action)
      Application.put_env(:samen_core, Samen.Automation.Action, extra: %{"page_someone" => Samen.WebTest.PageSomeone})

      on_exit(fn ->
        if previous, do: Application.put_env(:samen_core, Samen.Automation.Action, previous), else: Application.delete_env(:samen_core, Samen.Automation.Action)
      end)

      {wf, socket} = editing(org_id)
      assert html(event(socket, "change_action", %{"action" => %{"kind" => "page_someone"}})) =~ ~s(name="action[settings]")
      assert html(add(socket, %{"kind" => "page_someone", "settings" => "level=high"})) =~ "level"
      assert reload!(wf.id).actions == [%{"kind" => "page_someone", "level" => "high"}]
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
    assert Samen.Web.Router.__routes__(:automation, "/automation") == [{"/automation", BuilderLive}]
  end
end
