defmodule Samen.Web.AutomationRunsTest do
  @moduledoc """
  The pages of the runs (ADR-061 §6): the list, one run with its decision, and "My decisions". Real logins, real memberships and
  the real lifecycle of a page, so the role is the one the membership row holds at the click. Each refusal has its control.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Automation.Decide
  alias Samen.Web.Automation.{DecisionsLive, RunLive, RunReads, RunsLive}
  alias Samen.Web.{ListState, TenantActor}
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.Automation.{Run, Transition, Workflow}
  alias Samen.Scopes.Primitives.Notification
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  import Samen.WebTest.AutomationRuns, only: [ask: 2, now: 1, out: 2, out: 3, start!: 1, workflow!: 3, workflow!: 4]

  setup do
    R.wire!()
    H.wire_notices()
    ctx = H.setup_accounts()
    Map.put(ctx, :ids, Map.new([:owner, :admin, :member, :viewer], &{&1, SpineAccounts.user_id(ctx[&1], ctx.org_id)}))
  end

  @yes_no [%{"key" => "yes", "label" => "Go ahead", "to" => "end"}, %{"key" => "no", "label" => nil, "to" => "end"}]

  defp waiting!(ctx, config \\ %{"role" => "admin"}, outcomes \\ @yes_no, attrs \\ %{}) do
    run = ctx.org_id |> workflow!(ctx.ids.owner, [ask(config, outcomes)], attrs) |> start!()
    assert run.state == :waiting
    run
  end

  defp login(ctx, role), do: H.log_in(Map.fetch!(ctx, role))
  defp run_page(ctx, role, run), do: H.open_socket(login(ctx, role), RunLive, "/automation/runs/:id", ctx.org_id, %{"id" => run.id})
  defp runs_page(ctx, role, extra \\ %{}), do: H.open_socket(login(ctx, role), RunsLive, "/automation/runs", ctx.org_id, extra)
  defp decisions(ctx, role), do: H.open_socket(login(ctx, role), DecisionsLive, "/automation/decisions", ctx.org_id)

  defp html(view, socket), do: render_html(view, socket.assigns)
  defp click(socket, choice, more \\ %{}), do: H.live_event(RunLive, "decide", Map.merge(%{"choice" => choice, "seq" => "1", "note" => ""}, more), socket)
  defp said(socket), do: {elem(socket.assigns.said, 0), socket.assigns.said |> elem(1) |> List.wrap() |> Enum.map_join("", &to_string/1)}
  defp listed(socket), do: Enum.map(socket.assigns.page.items, & &1.id)

  # A workflow with open runs cannot be deleted.
  defp delete_workflow!(run) do
    Samen.WebTest.Repo.query!("UPDATE war_run SET war_state = 'cancelled' WHERE war_id = $1", [Ecto.UUID.dump!(run.id)])
    Workflow |> Ash.get!(run.workflow_id, authorize?: false) |> Ash.destroy!(authorize?: false)
  end

  describe "the page of a run" do
    test "shows every role where the run is, and the form only to somebody who can decide", ctx do
      run = waiting!(ctx)

      for {role, decides?} <- [viewer: false, member: false, admin: true, owner: true] do
        page = html(RunLive, run_page(ctx, role, run))
        assert page =~ "Approve the offer"
        assert page =~ "Is the price right?"
        assert page =~ ~s(id="run-decision") == decides?
        assert page =~ "It is for an admin." == not decides?
        assert page =~ ~s(id="cancel-run") == decides?
        refute page =~ ~s(id="release-run")
      end
    end

    test "takes the decision with its note, and shows who took it", ctx do
      run = waiting!(ctx)
      socket = ctx |> run_page(:admin, run) |> click("yes", %{"note" => "Agreed on the phone"})
      assert said(socket) == {:ok, "Your decision was recorded."}
      assert %{state: :succeeded} = now(run)

      page = html(RunLive, socket)
      assert page =~ "Is the price right? Go ahead"
      assert page =~ ctx.admin.email
      assert page =~ "Agreed on the phone"
      refute page =~ ~s(id="run-decision")
      refute page =~ ~s(id="cancel-run")
    end

    test "refuses the click of a member, of somebody who has lost the role, and a choice that is none", ctx do
      run = waiting!(ctx)
      assert {:error, "You cannot take this decision." <> _} = ctx |> run_page(:member, run) |> click("yes") |> said()

      admin = run_page(ctx, :admin, run)
      assert {:error, "That is not a choice" <> _} = admin |> click("maybe") |> said()
      assert {:error, "That is not a choice" <> _} = admin |> click("yes", %{"seq" => "1; drop"}) |> said()
      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
      demoted = click(admin, "yes")
      assert {:error, "You cannot take this decision." <> _} = said(demoted)
      refute html(RunLive, demoted) =~ ~s(id="run-decision")
      assert %{state: :waiting} = now(run)

      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
      assert {:ok, _} = admin |> click("yes") |> said()
      assert %{state: :succeeded} = now(run)
    end

    test "of somebody who was suspended is emptied at the click", ctx do
      run = waiting!(ctx)
      admin = run_page(ctx, :admin, run)
      SpineAccounts.suspend!(ctx.admin, ctx.org_id)
      gone = click(admin, "yes")
      assert %{actor_state: :denied, run: nil, history: []} = gone.assigns
      refute html(RunLive, gone) =~ "Is the price right?"
      assert %{state: :waiting} = now(run)
    end

    test "that is out of date says who decided, and changes nothing", ctx do
      run = waiting!(ctx)
      late = run_page(ctx, :owner, run)
      assert {:ok, _} = ctx |> run_page(:admin, run) |> click("no") |> said()

      assert {:error, text} = late |> click("yes") |> said()
      assert text =~ ctx.admin.email <> " decided this on "
      assert text =~ ": No."
      assert text =~ "Nothing was changed."
      assert [%{outcome: "no"}] = Transition |> Ash.Query.filter(run_id == ^run.id and cause == :click) |> Ash.read!(authorize?: false)
    end

    test "that is out of date says when the run was cancelled, or its time ran out", ctx do
      run = waiting!(ctx)
      late = run_page(ctx, :owner, run)
      cancelled = H.live_event(RunLive, "cancel", %{}, run_page(ctx, :admin, run))
      assert said(cancelled) == {:ok, "The run was cancelled."}
      assert {:error, text} = late |> click("yes") |> said()
      assert text =~ ctx.admin.email <> " cancelled this run on "

      timed = waiting!(ctx, %{"role" => "admin", "timeout_minutes" => 5}, @yes_no ++ [out("timeout", "end")])
      late = run_page(ctx, :owner, timed)
      Samen.WebTest.Repo.query!("UPDATE war_run SET war_wake_at = now() - interval '1 minute' WHERE war_id = $1", [Ecto.UUID.dump!(timed.id)])
      assert {:error, "The time limit has passed." <> _} = late |> click("yes") |> said()
      :ok = Samen.Automation.Engine.wake(now(timed))
      assert {:error, "The time limit passed on " <> _} = late |> click("yes") |> said()
    end

    test "says who chose first when two people are needed, and does not let that person confirm", ctx do
      Samen.WebTest.Approvals.wire!()
      run = waiting!(ctx, %{"role" => "admin"}, [out("yes", "end", %{"second_person" => true})])
      first = ctx |> run_page(:admin, run) |> click("yes")
      assert {:ok, "Your choice was recorded. Somebody else" <> _} = said(first)
      assert html(RunLive, first) =~ "You chose this. Somebody else has to confirm it."
      assert {:error, "You made this choice already." <> _} = first |> click("yes") |> said()

      second = run_page(ctx, :owner, run)
      assert html(RunLive, second) =~ ctx.admin.email <> " chose this. Confirm it"
      assert {:ok, "Your decision was recorded."} = second |> click("yes") |> said()
      assert %{state: :succeeded} = now(run)
    end

    test "is not found for another organisation, an unknown id and a deleted workflow", ctx do
      run = waiting!(ctx)
      other = H.setup_accounts()
      theirs = %{other | org_id: other.org_id} |> Map.put(:ids, %{owner: SpineAccounts.user_id(other.owner, other.org_id)}) |> waiting!()

      for id <- [theirs.id, Ash.UUID.generate(), "none"] do
        page = html(RunLive, run_page(ctx, :owner, %{id: id}))
        assert page =~ "Run not found"
        refute page =~ "Approve the offer"
      end

      assert html(RunLive, run_page(ctx, :owner, run)) =~ "Approve the offer"
      delete_workflow!(run)
      assert html(RunLive, run_page(ctx, :owner, run)) =~ "Run not found"
    end

    test "lets an admin cancel, and nobody else", ctx do
      run = waiting!(ctx)
      for role <- [:viewer, :member], do: assert({:error, "Only an admin" <> _} = ctx |> run_page(role, run) |> then(&H.live_event(RunLive, "cancel", %{}, &1)) |> said())
      assert %{state: :waiting} = now(run)
      page = run_page(ctx, :admin, run)
      assert {:ok, _} = RunLive |> H.live_event("cancel", %{}, page) |> said()
      assert %{state: :cancelled} = now(run)
      assert {:error, "This run has ended already."} = RunLive |> H.live_event("cancel", %{}, page) |> said()
    end

    test "lets an admin release held runs, and nobody else", ctx do
      run = waiting!(ctx)
      Samen.WebTest.Repo.query!("UPDATE war_run SET war_held_at = now() WHERE war_id = $1", [Ecto.UUID.dump!(run.id)])
      member = run_page(ctx, :member, run)
      refute html(RunLive, member) =~ ~s(id="release-run")
      assert {:error, "Only an admin" <> _} = RunLive |> H.live_event("release", %{}, member) |> said()
      assert now(run).held_at

      admin = run_page(ctx, :admin, run)
      assert html(RunLive, admin) =~ ~s(id="release-run")
      assert html(RunLive, admin) =~ "Held"
      assert {:ok, _} = RunLive |> H.live_event("release", %{}, admin) |> said()
      refute now(run).held_at
    end

    test "names the host of a webhook and never its address, also for a run of the earlier format", ctx do
      steps = [%{"key" => "s1", "kind" => "actions", "title" => nil, "config" => %{"actions" => [%{"kind" => "webhook", "url_host" => "hooks.example.test"}]}, "outcomes" => [out("ok", "end")]}]
      old = %{"actions" => [%{"kind" => "webhook", "url" => "https://old.example.test/T0/secret-path"}]}
      run = waiting!(ctx)

      for {definition, host} <- [{%{"steps" => steps}, "hooks.example.test"}, {old, "old.example.test"}] do
        Samen.WebTest.Repo.query!("UPDATE war_run SET war_definition = $2 WHERE war_id = $1", [Ecto.UUID.dump!(run.id), definition])
        page = html(RunLive, run_page(ctx, :owner, run))
        assert page =~ "Webhook to #{host}"
        refute page =~ "secret-path"
      end
    end

    test "says that it could not be read, instead of that it is not there", ctx do
      run = waiting!(ctx)
      login = login(ctx, :owner)
      open = fn -> html(RunLive, H.open_socket(login, RunLive, "/automation/runs/:id", ctx.org_id, %{"id" => run.id})) end
      inject_read_faults([:automation_get_run])
      refute open.() =~ "Run not found"
      clear_read_faults()
      inject_read_faults([:automation_run_history])
      assert open.() =~ ~s(<p role="alert">)
      clear_read_faults()
      refute open.() =~ ~s(<p role="alert">)
    end

    test "can be used with a keyboard and a screen reader", ctx do
      run = waiting!(ctx)
      socket = run_page(ctx, :admin, run)
      page = html(RunLive, socket)
      assert page =~ ~s(<label for="decision-note")
      assert page =~ ~s(aria-describedby="decision-note-help")
      assert page =~ ~r/<button[^>]*type="submit"[^>]*name="choice"[^>]*value="yes"/ or page =~ ~r/<button[^>]*name="choice"/
      assert page =~ ~s(aria-current="step")
      # The form moves the focus to the place its answer is written, so a refusal is not missed when the form stays.
      assert page =~ ~s(phx-submit="[[&quot;focus&quot;,{&quot;to&quot;:&quot;#run-answer&quot;}],[&quot;push&quot;,{&quot;event&quot;:&quot;decide&quot;}]]")
      assert page =~ ~s(<div id="run-answer" class="wf-answer" tabindex="-1">)
      assert html(RunLive, click(socket, "yes")) =~ ~r/id="run-answer"[^>]*>\s*<div[^>]*>\s*<div id="run-said"[^>]*role="status"/
      assert html(RunLive, click(socket, "yes")) =~ ~r/id="run-said"[^>]*role="alert"/
    end
  end

  describe "the list of runs" do
    test "is the organisation's own, newest first, and of one workflow when it is named", ctx do
      first = waiting!(ctx)
      second = waiting!(ctx, %{"role" => "admin"}, @yes_no, %{name: "Check the stock"})
      other = H.setup_accounts()
      theirs = waiting!(Map.put(other, :ids, %{owner: SpineAccounts.user_id(other.owner, other.org_id)}))

      for role <- [:viewer, :admin] do
        assert ctx |> runs_page(role) |> listed() |> Enum.sort() == Enum.sort([first.id, second.id])
      end

      login = login(ctx, :owner)
      of = fn id -> login |> H.open_socket(RunsLive, "/automation/runs", ctx.org_id, %{"workflow" => id}) |> listed() end
      assert of.(first.workflow_id) == [first.id]
      assert of.(theirs.workflow_id) == []
      assert of.("none") == []
      assert [theirs.id] == other |> Map.put(:org_id, other.org_id) |> runs_page(:owner) |> listed()
    end

    test "leaves out the runs of a workflow the person cannot read, also when the policy of the run would let them", ctx do
      seen = waiting!(ctx)
      hidden = waiting!(ctx)
      delete_workflow!(hidden)
      assert Run |> Ash.read!(scope: runs_page(ctx, :owner).assigns.acting_scope) |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([seen.id, hidden.id])
      assert ctx |> runs_page(:member) |> listed() == [seen.id]
    end

    test "is filtered by the name of the workflow or by the state", ctx do
      waiting = waiting!(ctx)
      done = waiting!(ctx, %{"role" => "admin"}, @yes_no, %{name: "Check the stock"})
      click(run_page(ctx, :admin, done), "yes")
      socket = runs_page(ctx, :member)
      filter = fn text -> RunsLive |> H.live_event("filter", %{"filter" => text}, socket) |> listed() |> Enum.sort() end
      assert filter.("STOCK") == [done.id]
      assert filter.("waiting") == [waiting.id]
      assert filter.("nothing like it") == []
      assert filter.("") == Enum.sort([waiting.id, done.id])
    end

    test "lets an admin cancel all open runs of the workflow, and nobody else", ctx do
      wf = workflow!(ctx.org_id, ctx.ids.owner, [ask(%{"role" => "admin"}, @yes_no)])
      runs = for _ <- 1..2, do: start!(wf)
      elsewhere = waiting!(ctx)
      page = fn role -> runs_page(ctx, role, %{"workflow" => wf.id}) end

      member = page.(:member)
      refute html(RunsLive, member) =~ ~s(id="cancel-runs")
      assert {:error, "Only an admin" <> _} = RunsLive |> H.live_event("cancel_all", %{}, member) |> said()
      assert Enum.all?(runs, &(now(&1).state == :waiting))

      admin = page.(:admin)
      assert html(RunsLive, admin) =~ ~s(id="cancel-runs")
      assert said(H.live_event(RunsLive, "cancel_all", %{}, admin)) == {:ok, "2 runs were cancelled."}
      assert Enum.all?(runs, &(now(&1).state == :cancelled))
      assert now(elsewhere).state == :waiting
      assert said(H.live_event(RunsLive, "cancel_all", %{}, admin)) == {:ok, "No run was open."}
      assert {:error, _} = ctx |> runs_page(:admin) |> then(&H.live_event(RunsLive, "cancel_all", %{}, &1)) |> said()
    end

    test "lets an admin release the held runs of the workflow, and nobody else", ctx do
      run = waiting!(ctx)
      Samen.WebTest.Repo.query!("UPDATE war_run SET war_held_at = now() WHERE war_id = $1", [Ecto.UUID.dump!(run.id)])
      release = fn role -> ctx |> runs_page(role, %{"workflow" => run.workflow_id}) |> then(&H.live_event(RunsLive, "release", %{}, &1)) |> said() end
      assert {:error, "Only an admin" <> _} = release.(:member)
      assert now(run).held_at
      assert release.(:admin) == {:ok, "1 held run goes on."}
      refute now(run).held_at
    end

    test "says that it could not be read, and that an app keeps no log", ctx do
      waiting!(ctx)
      socket = runs_page(ctx, :owner)
      inject_read_faults([:automation_runs_page])
      assert H.live_event(RunsLive, "list_retry", %{}, socket).assigns.list_error
      clear_read_faults()
      refute H.live_event(RunsLive, "list_retry", %{}, socket).assigns.list_error

      bare = build_mount(:crm)
      refute RunReads.configured?(bare)
      for {view, args} <- [{RunsLive, [ctx.org_id]}, {DecisionsLive, [ctx.org_id]}], do: assert(render_live(view, bare, args) =~ "keeps no log of runs")
      assert render_live(RunLive, bare, [ctx.org_id, Ash.UUID.generate()]) =~ "Run not found"
    end
  end

  describe "my decisions" do
    test "are the runs that wait for my role or for me, and no other", ctx do
      for_member = waiting!(ctx, %{"role" => "member"})
      for_admin = waiting!(ctx, %{"role" => "admin"})
      for_owner = waiting!(ctx, %{"role" => "owner"})
      for_viewer = waiting!(ctx, %{"user_id" => ctx.ids.viewer})
      timer = [%{"key" => "pause", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 60}, "outcomes" => [out("done", "end")]}]
      assert %{state: :waiting} = ctx.org_id |> workflow!(ctx.ids.owner, timer) |> start!()

      expected = %{
        viewer: [for_viewer.id],
        member: [for_member.id],
        admin: [for_member.id, for_admin.id],
        owner: [for_member.id, for_admin.id, for_owner.id]
      }

      for {role, runs} <- expected, do: assert(ctx |> decisions(role) |> listed() |> Enum.sort() == Enum.sort(runs), "#{role}")
      click(run_page(ctx, :admin, for_admin), "yes")
      assert ctx |> decisions(:admin) |> listed() == [for_member.id]
    end

    test "each lead to their run, and follow a change of role", ctx do
      run = waiting!(ctx)
      socket = decisions(ctx, :admin)
      assert html(DecisionsLive, socket) =~ ~s(href="/automation/runs/#{run.id}?org=#{ctx.org_id}")
      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
      assert listed(H.live_event(DecisionsLive, "list_retry", %{}, socket)) == []
      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
      assert listed(H.live_event(DecisionsLive, "list_retry", %{}, socket)) == [run.id]
    end

    test "of the operator plane are none, and its page of a run has no button", ctx do
      run = waiting!(ctx)
      mount = build_mount(:automation, plane: :operator, target_org_id: ctx.org_id)
      scope = Samen.Web.Mount.scope(mount, ctx.org_id)
      assert RunReads.decisions_page(mount, scope, %ListState{sort: {:inserted_at, :asc}}).items == []

      page = render_live(RunLive, mount, [ctx.org_id, run.id])
      assert page =~ "Is the price right?"
      for control <- ["id=\"decide-", "cancel-run", "release-run"], do: refute(page =~ control)
      assert {:error, :forbidden} = Decide.decide(TenantActor.write_scope(mount, ctx.org_id, scope), run.id, 1, "yes")
      assert html(RunLive, run_page(ctx, :admin, run)) =~ ~s(id="decide-)
    end
  end

  describe "the notification" do
    defp told(ctx), do: Notification |> Ash.Query.filter(org_id == ^ctx.org_id and event_type == "workflow_decision") |> Ash.read!(authorize?: false)

    test "goes to the active members who hold the role, and no other", ctx do
      waiting!(ctx)
      assert ctx |> told() |> Enum.map(& &1.recipient_id) |> Enum.sort() == Enum.sort([ctx.ids.admin, ctx.ids.owner])
      SpineAccounts.suspend!(ctx.admin, ctx.org_id)
      waiting!(ctx)
      assert ctx |> told() |> Enum.frequencies_by(& &1.recipient_id) == %{ctx.ids.admin => 1, ctx.ids.owner => 2}
    end

    test "is sent to nobody when the run was decided before the job ran", ctx do
      run = waiting!(ctx)
      told = length(told(ctx))
      job = %Oban.Job{args: %{"run_id" => run.id, "org_id" => ctx.org_id, "seq" => run.step_seq}}
      assert :ok = Samen.Automation.AskWorker.perform(job)
      assert length(told(ctx)) == 2 * told
      click(run_page(ctx, :admin, run), "yes")
      assert :ok = Samen.Automation.AskWorker.perform(job)
      assert length(told(ctx)) == 2 * told
    end

    test "is linked to the run in the inbox, and carries no title", ctx do
      run = waiting!(ctx)
      inbox = H.open_socket(login(ctx, :admin), Samen.Web.Notifications.InboxLive, "/notifications", ctx.org_id)
      page = render_html(Samen.Web.Notifications.InboxLive, inbox.assigns)
      assert page =~ ~s(href="/automation/runs/#{run.id}?org=#{ctx.org_id}")
      assert page =~ "A workflow waits for a decision that you can take."
      refute page =~ "Is the price right?"
    end
  end

  describe "the notice of a notify action" do
    use Samen.MaskingCase

    test "says which workflow and which step, and the inbox links it to the run; an operator sees the mask", ctx do
      notify = %{"key" => "s1", "kind" => "actions", "title" => "Tell the admin", "config" => %{"actions" => [%{"kind" => "notify", "recipient" => ctx.ids.admin}]}, "outcomes" => [out("ok", "end"), out("failed", "end_failed")]}
      run = ctx.org_id |> workflow!(ctx.ids.owner, [notify]) |> start!()
      assert run.state == :succeeded
      text = ~s(The workflow "Approve the offer" reached the step "Tell the admin".)

      inbox = H.open_socket(login(ctx, :admin), Samen.Web.Notifications.InboxLive, "/notifications", ctx.org_id)
      page = render_html(Samen.Web.Notifications.InboxLive, inbox.assigns)
      assert page =~ Phoenix.HTML.Safe.to_iodata(text) |> IO.iodata_to_binary()
      assert page =~ ~s(href="/automation/runs/#{run.id}?org=#{ctx.org_id}")

      [notice] = Notification |> Ash.Query.filter(org_id == ^ctx.org_id and event_type == "workflow.fired") |> Ash.Query.ensure_selected([:rendered_body]) |> Ash.read!(authorize?: false)
      tenant = resolve_on_plane(notice, Notification, :tenant, repo: Samen.WebTest.Repo).rendered_body
      operator = resolve_on_plane(notice, Notification, :operator, repo: Samen.WebTest.Repo).rendered_body
      assert_two_plane!(tenant, operator, text)
      assert_masked_dom!("<td>#{operator}</td>", [text])
      assert_leak_detected!("<td>#{tenant}</td>", text)
      refute inspect(notice.metadata) =~ "Approve the offer"
    end
  end

  test "a person who is no member sees none of the pages", ctx do
    run = waiting!(ctx)
    socket = run_page(ctx, :member, run)
    SpineAccounts.suspend!(ctx.member, ctx.org_id)
    assert %{actor_state: :denied, page: %{items: []}} = RunsLive |> H.navigate(runs_socket(socket)) |> Map.fetch!(:assigns)
  end

  # The run list, opened with the session of a page that is open already.
  defp runs_socket(socket), do: RunsLive.load(%{socket | view: RunsLive}, socket.assigns.org_id)

  describe "an organization that is suspended" do
    # it waits, and then tells an admin
    defp wait_and_tell(ctx) do
      tell = %{"actions" => [%{"kind" => "notify", "recipient" => ctx.ids.admin}]}

      [
        %{"key" => "w", "kind" => "wait", "title" => "Wait", "config" => %{"mode" => "for", "minutes" => 5}, "outcomes" => [out("done", "t")]},
        %{"key" => "t", "kind" => "actions", "title" => "Tell", "config" => tell, "outcomes" => [out("ok", "end"), out("failed", "end_failed")]}
      ]
    end

    # What the operator does on the account's page.
    defp account!(org_id, action) do
      scope = %Samen.Scope{actor: %{id: nil, org_id: org_id, kind: :tenant, plane: :tenant}}

      Samen.Scopes.Identity.Org
      |> Ash.get!(org_id, authorize?: false)
      |> Ash.Changeset.new()
      |> Ash.Changeset.set_context(%{samen_operator_write: true, samen_operator_id: Ash.UUID.generate(), samen_reason: "other"})
      |> Ash.Changeset.for_update(action, %{}, scope: scope, authorize?: false)
      |> Ash.update!()
    end

    defp time_passes!(runs) do
      for run <- runs, do: Samen.WebTest.Repo.query!("UPDATE war_run SET war_wake_at = now() - interval '1 minute' WHERE war_id = $1", [Ecto.UUID.dump!(run.id)])
      for run <- runs, do: Samen.Automation.Engine.wake(now(run))
      R.drain()
    end

    test "holds a run whose time came, and lets it go on when the suspension is lifted; the run of an owner who left stays", ctx do
      run = ctx.org_id |> workflow!(ctx.ids.owner, wait_and_tell(ctx)) |> start!()
      left = ctx.org_id |> workflow!(ctx.ids.member, wait_and_tell(ctx)) |> start!()
      stopped = ctx.org_id |> workflow!(ctx.ids.owner, wait_and_tell(ctx)) |> start!()
      Samen.WebTest.Repo.query!("UPDATE war_run SET war_held_at = now() WHERE war_id = $1", [Ecto.UUID.dump!(stopped.id)])
      Samen.WebTest.Repo.query!("UPDATE wwa_workflow SET wwa_status = 'paused' WHERE wwa_id = $1", [Ecto.UUID.dump!(stopped.workflow_id)])
      assert Enum.map([run, left, stopped], & &1.state) == [:waiting, :waiting, :waiting]

      SpineAccounts.suspend!(ctx.member, ctx.org_id)
      account!(ctx.org_id, :suspend)
      time_passes!([run, left])
      assert Enum.all?([run, left], &(now(&1).held_at && now(&1).state not in [:succeeded, :failed]))

      account!(ctx.org_id, :resume)
      R.drain()
      assert now(run).state == :succeeded
      assert now(left).held_at
      assert now(stopped).held_at

      # CONTROL: nothing of the organization is held up any more
      assert start!(workflow!(ctx.org_id, ctx.ids.owner, wait_and_tell(ctx))).state == :waiting
    end
  end
end
