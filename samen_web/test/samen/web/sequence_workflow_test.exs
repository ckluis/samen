defmodule Samen.Web.SequenceWorkflowTest do
  @moduledoc """
  A sequence that is a workflow (ADR-061 §9): the command that makes one of each stored sequence, against real memberships, and the pages on which
  an admin writes the emails and lets members enroll contacts, a member enrolls one, and everybody sees what became of each email.
  """
  use Samen.WebTest.DataCase, async: false

  import Samen.VaultTokenAssert
  import Samen.WebTest.AutomationRuns, only: [form: 1]
  import Samen.WebTest.EmailRuns, only: [enroll!: 3, resource_key: 0, sequence!: 1, sequence!: 2, steps: 0]

  alias Mix.Tasks.Samen.Sequences.Convert, as: Task
  alias Samen.Automation.Runs
  alias Samen.Sequences.{Convert, Door}
  alias Samen.Web.Automation.{EditorLive, RunLive}
  alias Samen.Web.CRM.SequencesLive
  alias Samen.Scopes.Outreach
  alias Samen.WebTest.{EmailRuns, SpineAccounts}
  alias Samen.WebTest.Automation.{Run, Workflow}
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.EmailRuns.Provider
  alias Samen.WebTest.RoleHarness, as: H

  setup do
    ctx = H.setup_accounts()
    EmailRuns.wire!()
    Map.put(ctx, :ids, Map.new([:owner, :admin, :member, :viewer], &{&1, SpineAccounts.user_id(ctx[&1], ctx.org_id)}))
  end

  defp sequence(id), do: Repo.get!(Outreach.Sequence, id)
  defp workflows, do: Workflow |> Ash.Query.ensure_selected([:org_id, :owner_id, :steps]) |> Ash.read!(authorize?: false)
  defp row(rows, sequence), do: Enum.find(rows, &(&1.id == sequence.id))
  defp runs, do: Ash.read!(Run, authorize?: false)

  describe "the command" do
    test "without --apply says what it would do, and changes nothing", ctx do
      sequence = sequence!(ctx.org_id)
      enroll!(ctx.org_id, sequence, R.person!(ctx.org_id))
      assert {:ok, [%{state: :converts, emails: 2, open: 1, owner_id: owner}]} = Convert.dry_run(Outreach)
      assert owner == ctx.ids.owner

      assert ["1 sequence(s): 1 would be converted; nothing was changed; 0 are workflows already, 0 stay", line, "1 enrollment(s) are open; the sequences finish them"] = Task.lines(Outreach, false)
      assert line == "converts sequence #{sequence.id} org #{ctx.org_id}, 2 email(s), 1 open, owner #{owner}"
      assert workflows() == []
      assert %{workflow_id: nil} = sequence(sequence.id)
    end

    test "makes one workflow of a sequence, which a member can enroll a contact in at once; a second time it makes none", ctx do
      sequence = sequence!(ctx.org_id)
      assert ["1 sequence(s): 1 converted; 0 are workflows already, 0 stay" | _] = Task.lines(Outreach, true)
      assert [%{name: "Onboarding drip", status: :active, trigger_kind: :manual} = workflow] = workflows()
      assert workflow.owner_id == ctx.ids.owner
      assert workflow.resource_key == resource_key()
      assert %{workflow_id: id, status: :active} = sequence(sequence.id)
      assert id == workflow.id

      assert Enum.map(workflow.steps, &{&1["key"], &1["kind"], Map.new(&1["outcomes"], fn way -> {way["key"], way["to"]} end)}) == [
               {"email_1", "email", %{"sent" => "before_2", "replied" => "end", "refused" => "end", "unknown" => "ask_1"}},
               {"ask_1", "person", %{"go_on" => "before_2", "again" => "email_1"}},
               {"before_2", "wait", %{"done" => "end", "timeout" => "email_2"}},
               {"email_2", "email", %{"sent" => "end", "replied" => "end", "refused" => "end", "unknown" => "ask_2"}},
               {"ask_2", "person", %{"go_on" => "end", "again" => "email_2"}}
             ]

      assert %{"mode" => "event", "event" => "replied", "timeout_minutes" => 1440} = Enum.at(workflow.steps, 2)["config"]

      assert ["1 sequence(s): 0 converted; 1 are workflows already, 0 stay" | _] = Task.lines(Outreach, true)
      assert length(workflows()) == 1

      person = R.person!(ctx.org_id)
      scope = Samen.Scope.new(%{id: ctx.ids.member, org_id: ctx.org_id, role: :member})
      assert :ok = Samen.Web.CRM.SequencesReads.enroll_person(scope, sequence(sequence.id), person.id)
      R.drain()
      assert Provider.sent() == [{"quillon@example.test", "Hello"}]
    end

    test "RED: while Outreach is off nobody is enrolled in it, by the sequence or its workflow; CONTROL: on, they are", ctx do
      on_exit(fn -> Application.delete_env(:samen_core, Samen.Suites) end)
      sequence = sequence!(ctx.org_id)
      Task.lines(Outreach, true)
      sequence = sequence(sequence.id)
      person = R.person!(ctx.org_id)
      scope = Samen.Scope.new(%{id: ctx.ids.member, org_id: ctx.org_id, role: :member})

      Application.put_env(:samen_core, Samen.Suites, off: [:outreach])
      assert {:error, _refused} = Samen.Web.CRM.SequencesReads.enroll_person(scope, sequence, person.id)
      R.drain()
      assert {runs(), Provider.sent()} == {[], []}
      Application.delete_env(:samen_core, Samen.Suites)
      assert :ok = Samen.Web.CRM.SequencesReads.enroll_person(scope, sequence, person.id)
      R.drain()
      assert [_run] = runs()
      assert Provider.sent() == [{"quillon@example.test", "Hello"}]
    end

    test "leaves open enrollments to the sequence, and enrolls nobody twice", ctx do
      sequence = sequence!(ctx.org_id)
      {old, new} = {R.person!(ctx.org_id), R.person!(ctx.org_id)}
      enrollment = enroll!(ctx.org_id, sequence, old)
      before = Repo.get!(Outreach.Enrollment, enrollment.id)
      Task.lines(Outreach, true)
      assert Repo.get!(Outreach.Enrollment, enrollment.id) == before
      assert Convert.open(Outreach) == {:ok, 1}
      assert runs() == []

      scope = Samen.Scope.new(%{id: ctx.ids.member, org_id: ctx.org_id, role: :member})
      assert {:error, "this contact is enrolled already"} = Samen.Web.CRM.SequencesReads.enroll_person(scope, sequence(sequence.id), old.id)
      assert :ok = Samen.Web.CRM.SequencesReads.enroll_person(scope, sequence(sequence.id), new.id)
      assert_raise Ash.Error.Invalid, fn -> enroll!(ctx.org_id, sequence, R.person!(ctx.org_id)) end

      # the sequence goes on with the one it has
      AshOban.Test.schedule_and_run_triggers(Outreach.Enrollment, repo: Repo)
      Oban.drain_queue(queue: :automation_timers, with_recursion: true)
      assert [%{enrollment_id: id, run_id: nil}] = Repo.all(Outreach.StepSend)
      assert id == enrollment.id
    end

    test "gives the workflow to the owner who has been there longest and is still active", ctx do
      second = ctx.admin
      SpineAccounts.set_role!(second, ctx.org_id, :owner)
      SpineAccounts.stamp_membership!(ctx.owner, ctx.org_id, 100)
      SpineAccounts.stamp_membership!(second, ctx.org_id, 50)
      sequence!(ctx.org_id)
      assert {:ok, [%{owner_id: first}]} = Convert.dry_run(Outreach)
      assert first == ctx.ids.owner

      SpineAccounts.suspend!(ctx.owner, ctx.org_id)
      assert {:ok, [%{owner_id: next}]} = Convert.dry_run(Outreach)
      assert next == SpineAccounts.user_id(second, ctx.org_id)
    end

    test "says why a sequence stays as it is, and converts the others", ctx do
      email = %{"delay_hours" => 0, "subject" => "S", "body" => "B"}
      many = List.duplicate(%{email | "delay_hours" => 1}, 26)

      stays = [
        {sequence!(ctx.org_id, %{status: :archived}), "it is archived"},
        {sequence!(ctx.org_id, %{steps: []}), "it has no emails"},
        {sequence!(ctx.org_id, %{steps: [email, %{email | "subject" => " "}]}), "email 2: the subject is empty or has a line break"},
        {sequence!(ctx.org_id, %{steps: [%{email | "body" => ""}]}), "email 1: the text is empty"},
        {sequence!(ctx.org_id, %{steps: many}), "it has more emails than a workflow can hold (25)"},
        {sequence!(Ash.UUID.generate()), "its organization has no active owner"}
      ]

      fits = [sequence!(ctx.org_id), sequence!(ctx.org_id, %{status: :draft}), sequence!(ctx.org_id, %{steps: Enum.take(many, 25)})]
      {:ok, rows} = Convert.apply(Outreach)
      for {sequence, reason} <- stays, do: assert(%{state: :stays, reason: ^reason} = row(rows, sequence))
      for sequence <- fits, do: assert(%{state: :converts, reason: nil} = row(rows, sequence))
      assert Enum.sort(Enum.map(workflows(), & &1.status)) == [:active, :active, :draft]
    end

    test "waits a plain time where the app reads no replies", ctx do
      Application.delete_env(:samen_core, Samen.Sequences.ReplyCheck)
      sequence!(ctx.org_id)
      {:ok, _rows} = Convert.apply(Outreach)
      assert [%{steps: steps}] = workflows()
      assert %{"config" => %{"mode" => "for", "minutes" => 1440}} = Enum.find(steps, &(&1["key"] == "before_2"))
    end
  end

  # ── the pages ───────────────────────────────────────────────────────────────────────────────────────────────────

  defp editor(ctx, nil), do: H.open_socket(H.log_in(ctx.admin), EditorLive, "/automation/new", ctx.org_id)
  defp editor(ctx, %{id: id}), do: H.open_socket(H.log_in(ctx.admin), EditorLive, "/automation/edit/:id", ctx.org_id, %{"id" => id})
  defp html(view, socket), do: render_html(view, socket.assigns)

  defp type(socket, path, value) do
    form = form(html(EditorLive, socket))
    assert get_in(form, ["w" | path]) != nil, "the page has no field #{inspect(path)}"
    H.live_event(EditorLive, "change", put_in(form, ["w" | path], value), socket)
  end

  defp save(socket), do: H.live_event(EditorLive, "save", form(html(EditorLive, socket)), socket)
  defp said(socket), do: with({_turn, kind, text} <- socket.assigns.said, do: {kind, text})
  defp workflow!(ctx, attrs \\ %{}), do: R.workflow!(ctx.org_id, ctx.ids.admin, steps(), Map.merge(%{name: "Welcome", resource_key: resource_key()}, attrs))
  defp opened!(ctx, workflow), do: Door.open(Samen.Scope.new(%{id: ctx.ids.admin, org_id: ctx.org_id, role: :admin}), workflow)
  defp sequences(ctx, role), do: H.open_socket(H.log_in(ctx[role]), SequencesLive, "/crm/sequences", ctx.org_id)

  describe "the editor" do
    test "writes an email and a wait for the reply; the lists offer them for contacts only", ctx do
      socket = ctx |> editor(nil) |> type(["name"], "Welcome") |> type(["trigger_kind"], "manual")
      refute html(EditorLive, socket) =~ "Send an email"
      socket = socket |> type(["resource_key"], "Samen.Scopes.Crm.Company")
      refute html(EditorLive, socket) =~ "Send an email"
      socket = socket |> type(["resource_key"], resource_key())
      assert html(EditorLive, socket) =~ "Send an email"

      socket = socket |> type(["steps", "0", "kind"], "email") |> save()
      assert {:problems, nil} = said(socket)
      assert html(EditorLive, socket) =~ "Write a subject, on one line."

      socket =
        socket
        |> type(["steps", "0", "subject"], " Welcome aboard ")
        |> type(["steps", "0", "text"], "Dear all,\r\n\r\nhello.")
        |> then(&H.live_event(EditorLive, "add_step", %{"after" => "s1", "outcome" => "sent"}, &1))
        |> type(["steps", "1", "kind"], "wait")
        |> type(["steps", "1", "mode"], "event")
        |> type(["steps", "1", "event"], "replied")
        |> type(["steps", "1", "amount"], "2")
        |> save()

      assert {:ok, "Saved as a draft." <> _} = said(socket)
      assert [%{steps: [email, wait]}] = workflows()
      assert email["config"] == %{"subject" => "Welcome aboard", "text" => "Dear all,\n\nhello."}
      assert Map.new(email["outcomes"], &{&1["key"], &1["to"]}) == %{"sent" => "s2", "replied" => "end", "refused" => "end_failed", "unknown" => "end_failed"}
      assert wait["config"] == %{"mode" => "event", "event" => "replied", "timeout_minutes" => 120}
    end

    test "says that emails need contacts, and that a wait for a reply needs an app that reads them", ctx do
      page = ctx |> editor(workflow!(ctx)) |> type(["resource_key"], "Samen.Scopes.Crm.Company") |> save()
      assert html(EditorLive, page) =~ "Only a workflow about contacts sends emails"

      Application.delete_env(:samen_core, Samen.Sequences.ReplyCheck)
      page = ctx |> editor(hd(workflows())) |> type(["steps", "0", "text"], "Another") |> save()
      assert html(EditorLive, page) =~ "This app does not read replies"
    end

    test "opens a stored email and saves nothing of it that was not changed", ctx do
      steps = put_in(steps(), [Access.at(0), "config", "text"], "One\r\nTwo")
      workflow = workflow!(ctx, %{steps: steps})
      socket = editor(ctx, workflow)
      assert {:ok, "There is nothing to save" <> _} = socket |> save() |> said()
      assert {:ok, "Saved."} = socket |> type(["steps", "0", "subject"], "Hi") |> save() |> said()
      assert [%{steps: [%{"config" => %{"subject" => "Hi", "text" => "One\r\nTwo"}} | _]}] = workflows()
    end

    test "lets an admin open and close the workflow to members, and shows no switch where there is nothing to open", ctx do
      workflow = workflow!(ctx)
      socket = editor(ctx, workflow)
      assert html(EditorLive, socket) =~ ~s(id="open-door")
      socket = H.live_event(EditorLive, "open_door", %{}, socket)
      assert {:ok, "Members can now enroll" <> _} = said(socket)
      assert html(EditorLive, socket) =~ ~s(id="close-door")
      assert Door.state(workflow) == {:ok, :open}

      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
      refused = H.live_event(EditorLive, "close_door", %{}, socket)
      refute html(EditorLive, refused) =~ ~s(id="close-door")
      assert Door.state(workflow) == {:ok, :open}

      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
      socket = H.live_event(EditorLive, "close_door", %{}, socket)
      assert {:ok, "Only admins can start" <> _} = said(socket)
      assert Door.state(workflow) == {:ok, :closed}

      plain = R.workflow!(ctx.org_id, ctx.ids.admin, [%{"key" => "a", "kind" => "actions", "title" => nil, "config" => %{"actions" => []}, "outcomes" => [R.out("ok", "end"), R.out("failed", "end")]}])
      refute html(EditorLive, editor(ctx, plain)) =~ ~s(id="workflow-door")
    end
  end

  describe "the page of the sequences" do
    test "enrolls a contact in the workflow, says when they are in it already, and leads to its runs", ctx do
      workflow = workflow!(ctx)
      :ok = opened!(ctx, workflow)
      person = R.person!(ctx.org_id)
      socket = sequences(ctx, :member)
      page = html(SequencesLive, socket)
      assert page =~ "a workflow; members enroll contacts"
      assert page =~ "3 step(s), 2 email(s)"
      assert page =~ "/automation/runs?org=#{ctx.org_id}&amp;workflow=#{workflow.id}"

      [%{id: sequence_id}] = socket.assigns.sequences
      click = fn socket, id -> H.live_event(SequencesLive, "enroll", %{"sequence_id" => sequence_id, "person_id" => id}, socket) end
      socket = click.(socket, person.id)
      assert {:ok, "Contact enrolled. The workflow is starting" <> _} = socket.assigns.enroll_notice
      R.drain()
      assert [%{state: :waiting, started_by: started_by} = run] = runs()
      assert started_by == ctx.ids.member
      assert Repo.aggregate(Outreach.Enrollment, :count) == 0

      assert {:error, "Not enrolled: this contact is enrolled already."} = click.(socket, person.id).assigns.enroll_notice
      assert {:error, "That is not a contact in this workspace."} = click.(socket, Ash.UUID.generate()).assigns.enroll_notice
      assert length(runs()) == 1

      # a viewer has no form, and the action refuses them as well
      refute html(SequencesLive, sequences(ctx, :viewer)) =~ ~s(id="sequences-enroll")
      assert {:ok, %{state: :cancelled}} = Runs.cancel(Samen.Scope.new(%{id: ctx.ids.admin, org_id: ctx.org_id, role: :admin}), run.id)
      viewer = Samen.Scope.new(%{id: ctx.ids.viewer, org_id: ctx.org_id, role: :viewer})
      assert {:error, _} = Samen.Web.CRM.SequencesReads.enroll_person(viewer, sequence(sequence_id), person.id)
      assert length(runs()) == 1
    end

    test "names the workflow as it is called now, and says when it is stopped or closed", ctx do
      workflow = workflow!(ctx)
      :ok = opened!(ctx, workflow)
      stopped = workflow |> Ash.Changeset.for_update(:update, %{name: "Renamed", status: :paused}, authorize?: false) |> Ash.update!()
      page = html(SequencesLive, sequences(ctx, :member))
      assert page =~ "Renamed" and page =~ "its workflow is stopped"
      refute page =~ "Welcome"

      :ok = Door.close(Samen.Scope.new(%{id: ctx.ids.admin, org_id: ctx.org_id, role: :admin}), stopped)
      page = html(SequencesLive, sequences(ctx, :member))
      assert page =~ "only admins start it"
      refute page =~ ~s(<option value="#{hd(Repo.all(Outreach.Sequence)).id}")
    end
  end

  describe "the page of a run" do
    test "shows every email and what became of it, and no time limit while one is on its way", ctx do
      workflow = workflow!(ctx)
      Provider.answer({:error, {:throttled, 60}})
      run = R.start!(workflow, R.person!(ctx.org_id))
      open = fn role, run -> html(RunLive, H.open_socket(H.log_in(ctx[role]), RunLive, "/automation/runs/:id", ctx.org_id, %{"id" => run.id})) end
      page = open.(:viewer, run)
      assert page =~ ~r/Email 1<\/b>: Queued/
      refute page =~ "Goes on"

      Provider.answer(:ok)
      Repo.query!("UPDATE oban_jobs SET scheduled_at = now(), state = 'available' WHERE state = 'scheduled'")
      R.drain()
      page = open.(:member, run)
      assert page =~ ~r/Email 1<\/b>: Delivered/
      assert page =~ "Email 1: Sent"
      assert page =~ "Goes on"
      refute_vault_token(page)

      Provider.answer({:error, :down})
      failed = R.start!(workflow, R.person!(ctx.org_id))
      page = open.(:admin, failed)
      assert page =~ "Not known whether it arrived"
      assert page =~ "The email provider gave an error."
    end

    test "has no list of emails for a run of a workflow that sends none", ctx do
      step = %{"key" => "w", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 60}, "outcomes" => [R.out("done", "end")]}
      run = R.start!(R.workflow!(ctx.org_id, ctx.ids.admin, [step]))
      page = html(RunLive, H.open_socket(H.log_in(ctx.admin), RunLive, "/automation/runs/:id", ctx.org_id, %{"id" => run.id}))
      refute page =~ ~s(id="run-emails")
      assert page =~ "Goes on"
    end
  end
end
