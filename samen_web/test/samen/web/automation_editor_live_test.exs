defmodule Samen.Web.AutomationEditorLiveTest.StandIn do
  @moduledoc "Stands in for the framework's Outreach: a mount with the contacts of the test host, and one record that sends events."
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(Samen.Web.AutomationEditorLiveTest.StandIn.Row)
  end

  def __samen_suite_id__, do: :outreach
  def __outreach__, do: %{contact: Samen.Scopes.Crm.Person, step_send: Samen.Web.AutomationEditorLiveTest.StandIn.Row, repo: Samen.WebTest.Repo}
end

defmodule Samen.Web.AutomationEditorLiveTest.StandIn.Row do
  @moduledoc false
  use Ash.Resource, domain: Samen.Web.AutomationEditorLiveTest.StandIn, data_layer: Ash.DataLayer.Ets

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    defaults([:read, create: :*])
  end

  changes do
    change(Samen.Automation.EventCapture)
  end
end

defmodule Samen.Web.AutomationEditorLiveTest do
  @moduledoc """
  The one editor of a workflow (ADR-061 §6), through the page itself: a change is posted as the browser posts the form that is
  shown. Real logins and memberships, so a role is the one the membership holds at the click. Each refusal has its control.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  alias Samen.Web.Automation.{EditorLive, Reads}
  alias Samen.Web.Mount
  alias Samen.WebTest.Automation.Workflow
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  import Samen.WebTest.AutomationRuns, only: [form: 1, out: 2, out: 3]

  @person "Samen.Scopes.Crm.Person"
  @address "https://hooks.example.com/in?key=s3cret"
  @events ~w(change save save_over load_theirs add_step remove_step move_step add_row remove_row)

  setup do
    ctx = H.setup_accounts()
    Map.put(ctx, :ids, Map.new([:owner, :admin, :member], &{&1, SpineAccounts.user_id(ctx[&1], ctx.org_id)}))
  end

  defp step(key, kind, config, outcomes, title \\ nil), do: %{"key" => key, "kind" => kind, "title" => title, "config" => config, "outcomes" => outcomes}
  defp actions(key, actions, to \\ "end", title \\ nil), do: step(key, "actions", %{"actions" => actions}, [out("ok", to), out("failed", "end_failed")], title)
  defp two(title \\ "Tell them"), do: [actions("a", [%{"kind" => "webhook", "url" => @address, "include" => []}], "b", title), actions("b", [])]
  defp workflow!(ctx, steps, attrs \\ %{}), do: R.workflow!(ctx.org_id, ctx.ids.admin, steps, Map.merge(%{resource_key: @person}, attrs))

  # Steps as an earlier release may have stored them; a save would judge them.
  defp put_steps!(wf, steps) do
    Samen.WebTest.Repo.query!("UPDATE wwa_workflow SET wwa_steps = $1 WHERE wwa_id = $2", [steps, Ecto.UUID.dump!(wf.id)])
    wf
  end

  defp stored(%{id: id}), do: Ash.get!(Workflow, id, authorize?: false)

  defp open(ctx, workflow, role \\ :admin)
  defp open(ctx, nil, role), do: H.open_socket(H.log_in(ctx[role]), EditorLive, "/automation/new", ctx.org_id)
  defp open(ctx, %{id: id}, role), do: H.open_socket(H.log_in(ctx[role]), EditorLive, "/automation/edit/:id", ctx.org_id, %{"id" => id})

  defp html(socket), do: render_html(EditorLive, socket.assigns)
  defp send!(socket, event, params \\ %{}), do: H.live_event(EditorLive, event, params, socket)
  defp save(socket), do: send!(socket, "save", form(html(socket)))

  # Somebody types into the form that is shown.
  defp type(socket, path, value) do
    form = form(html(socket))
    assert get_in(form, ["w" | path]) != nil, "the page has no field #{inspect(path)}"
    send!(socket, "change", put_in(form, ["w" | path], value))
  end

  defp add_step(socket, after_key, outcome), do: send!(socket, "add_step", %{"after" => after_key, "outcome" => outcome})
  defp add_row(socket, key, list), do: send!(socket, "add_row", %{"key" => key, "list" => list})
  defp said(socket), do: with({_turn, kind, text} <- socket.assigns.said, do: {kind, text})
  defp card(page, key), do: page |> String.split(~s(id="step-#{key}")) |> Enum.at(1) |> String.split("</section>") |> hd()

  describe "building" do
    test "a new workflow with every kind of step is built on the page, stored as a draft, and owned by who built it", ctx do
      socket =
        ctx
        |> open(nil)
        |> type(["name"], "Follow up")
        |> type(["trigger_kind"], "manual")
        |> type(["resource_key"], @person)
        |> add_row(nil, "conditions")
        |> type(["conditions", "0", "attribute"], "company_id")
        |> type(["conditions", "0", "op"], "not_nil")
        |> type(["steps", "0", "title"], "Say hello")
        |> add_row("s1", "actions")
        |> type(["steps", "0", "actions", "0", "kind"], "webhook")
        |> type(["steps", "0", "actions", "0", "url"], @address)
        |> add_step("s1", "ok")
        |> type(["steps", "1", "kind"], "condition")
        |> type(["steps", "1", "conditions", "0", "attribute"], "company_id")
        |> type(["steps", "1", "conditions", "0", "op"], "in")
        |> type(["steps", "1", "conditions", "0", "values"], "1\r\n2")
        |> add_step("s2", "true")
        |> type(["steps", "2", "kind"], "person")
        |> type(["steps", "2", "who"], "user:#{ctx.ids.member}")
        |> type(["steps", "2", "amount"], "2")
        |> type(["steps", "2", "unit"], "days")
        |> type(["steps", "2", "choices", "0", "label"], "Go ahead")
        |> add_step("s3", "yes")
        |> type(["steps", "3", "kind"], "wait")
        |> type(["steps", "3", "mode"], "until")
        |> type(["steps", "3", "attribute"], "updated_at")
        |> add_step("s3", "timeout")
        |> type(["steps", "3", "kind"], "wait")
        |> type(["steps", "3", "amount"], "90")
        |> type(["steps", "3", "unit"], "minutes")
        |> save()

      assert {:ok, "Saved as a draft." <> _} = said(socket)
      assert socket.redirected == {:live, :patch, %{kind: :push, to: "/automation/edit/#{socket.assigns.workflow_id}?org=#{ctx.org_id}"}}
      row = stored(%{id: socket.assigns.workflow_id})
      assert %{name: "Follow up", status: :draft, trigger_kind: :manual, conditions: [%{"attribute" => "company_id", "op" => "not_nil", "values" => []}]} = row
      assert row.owner_id == ctx.ids.admin

      assert row.steps == [
               actions("s1", [%{"kind" => "webhook", "url" => @address}], "s2", "Say hello"),
               step("s2", "condition", %{"conditions" => [%{"attribute" => "company_id", "op" => "in", "values" => ["1", "2"]}]}, [out("true", "s3"), out("false", "end")]),
               step("s3", "person", %{"user_id" => ctx.ids.member, "timeout_minutes" => 2880}, [out("yes", "s4", %{"label" => "Go ahead"}), out("no", "end", %{"label" => "No"}), out("timeout", "s5")]),
               step("s5", "wait", %{"mode" => "for", "minutes" => 90}, [out("done", "end")]),
               step("s4", "wait", %{"mode" => "until", "attribute" => "updated_at"}, [out("done", "end")])
             ]

      # The page goes on with what is stored, at the address of the workflow, and does not show the address of the webhook again.
      after_patch = H.navigate(EditorLive, %{socket | redirected: nil}, %{"id" => row.id})
      assert said(after_patch) == said(socket)
      refute html(after_patch) =~ "s3cret"
      assert {:ok, "There is nothing to save" <> _} = after_patch |> save() |> said()
    end

    test "steps, actions, conditions and choices are changed and removed", ctx do
      choices = [out("yes", "b", %{"label" => "Yes"}), out("no", "end")]
      wf = workflow!(ctx, [actions("a", [%{"kind" => "add_tag", "tag" => "x"}, %{"kind" => "notify"}], "ask"), step("ask", "person", %{"role" => "admin"}, choices), actions("b", [])], %{conditions: [%{"attribute" => "id", "op" => "not_nil", "values" => []}]})

      socket =
        ctx
        |> open(wf)
        |> send!("remove_row", %{"key" => "a", "list" => "actions", "index" => "0"})
        |> send!("remove_row", %{"list" => "conditions", "index" => "0"})
        |> send!("remove_row", %{"key" => "ask", "list" => "choices", "index" => "1"})
        |> type(["steps", "1", "who"], "role:owner")
        |> send!("remove_step", %{"key" => "b"})
        |> send!("move_step", %{"key" => "ask", "to" => "up"})
        |> send!("move_step", %{"key" => "ask", "to" => "down"})
        |> save()

      assert {:ok, "Saved."} = said(socket)
      assert %{conditions: [], steps: steps} = stored(wf)
      assert steps == [actions("a", [%{"kind" => "notify"}], "ask"), step("ask", "person", %{"role" => "owner"}, [out("yes", "end", %{"label" => "Yes"})])]
    end

    test "a workflow made with a list of actions opens as one step, and goes back as it was", ctx do
      wf = R.workflow!(ctx.org_id, ctx.ids.admin, nil, %{actions: [%{"kind" => "webhook", "url" => @address, "include" => []}, %{"kind" => "notify", "body" => "s3cret text"}], resource_key: @person})
      page = html(open(ctx, wf))
      assert page =~ "Step 1: Actions" and page =~ "Action 2"
      refute page =~ "Step 2"
      refute page =~ "s3cret"
      assert card(page, "s1") =~ "An address at hooks.example.com is stored."
      assert card(page, "s1") =~ "Also stored, and kept: Body."

      assert {:ok, "There is nothing to save" <> _} = ctx |> open(wf) |> save() |> said()
      renamed = ctx |> open(wf) |> type(["name"], "Renamed") |> save()
      assert said(renamed) == {:ok, "Saved."}
      row = stored(wf)
      assert %{name: "Renamed"} = row
      assert row.steps == wf.steps
    end

    test "a second person is offered for a role only, and only where the app is set up for it", ctx do
      wf = workflow!(ctx, [step("ask", "person", %{"role" => "admin"}, [out("yes", "end"), out("no", "end")])])
      offered? = fn socket -> html(socket) =~ "A second person has to confirm it" end
      refute offered?.(open(ctx, wf))

      Samen.WebTest.Approvals.wire!()
      socket = open(ctx, wf)
      assert offered?.(socket)
      refute offered?.(type(socket, ["steps", "0", "who"], "user:#{ctx.ids.member}"))
      assert {:ok, "Saved."} = socket |> type(["steps", "0", "choices", "0", "second_person"], "true") |> save() |> said()
      assert [%{"outcomes" => [%{"second_person" => true}, no]}] = stored(wf).steps
      refute is_map_key(no, "second_person")
    end
  end

  describe "a refusal" do
    test "stands at its step and in the list above, with a link; nothing is stored until all are put right", ctx do
      wf = workflow!(ctx, two())
      socket = ctx |> open(wf) |> type(["steps", "0", "title"], "New") |> add_step("a", "ok") |> type(["steps", "1", "kind"], "wait") |> add_step("a", "failed") |> add_row("s2", "actions")
      socket = socket |> type(["steps", "1", "actions", "0", "kind"], "send_email") |> save()
      page = html(socket)
      assert page =~ "2 things have to be put right first."
      assert page =~ ~s(href="#step-s1")
      # The answer of a save stands where the form moves the focus to.
      [_, answer] = Regex.run(~r{<div id="workflow-answer"[^>]* tabindex="-1">(.*?)<form id="workflow-form"}s, page)
      assert answer =~ "2 things have to be put right first."
      assert [_, focus, "save"] = Regex.run(~r{<form id="workflow-form"[^>]*phx-submit="\[\[&quot;focus&quot;,\{&quot;to&quot;:&quot;#([a-z-]+)&quot;\}\],\[&quot;push&quot;,\{&quot;event&quot;:&quot;(\w+)&quot;}, page)
      assert focus == "workflow-answer"
      assert card(page, "s1") =~ "Say how long, as a whole number greater than 0."
      refute card(page, "a") =~ "wf-problems"
      assert stored(wf).steps == wf.steps

      # The list follows what is typed, and the save goes through when it is empty.
      socket = type(socket, ["steps", "2", "amount"], "3")
      assert [%{step: "s2", message: "Action 1 (Send email): name the template."}] = socket.assigns.problems
      socket = type(socket, ["steps", "1", "actions", "0", "template_key"], "sorry")
      refute html(socket) =~ "workflow-problems"
      assert {:ok, "Saved."} = said(save(socket))
      assert ["a", "s2", "s1", "b"] = Enum.map(stored(wf).steps, & &1["key"])
    end

    test "of a removed step that had two ways on asks where the workflow goes now", ctx do
      wf = workflow!(ctx, [actions("a", [], "ask"), step("ask", "person", %{"role" => "admin"}, [out("yes", "b"), out("no", "end")]), actions("b", [])])
      socket = ctx |> open(wf) |> send!("remove_step", %{"key" => "ask"})
      assert html(socket) =~ "Say where the workflow goes now after step 1."
      assert card(html(socket), "a") =~ "Choose where to go"
      socket = save(socket)
      assert card(html(socket), "a") =~ "Say where the workflow goes after this step."
      assert {:ok, "Saved."} = socket |> type(["steps", "0", "to", "ok"], "b") |> save() |> said()
    end

    test "of a forged field, a person of another organisation or a forged step stores nothing", ctx do
      condition = step("a", "condition", %{"conditions" => [%{"attribute" => "id", "op" => "not_nil", "values" => []}]}, [out("true", "end"), out("false", "end")])
      wf = workflow!(ctx, [condition])
      socket = open(ctx, wf)
      forged = type(socket, ["steps", "0", "conditions", "0", "attribute"], "full_name") |> save()
      assert card(html(forged), "a") =~ "a field that a workflow cannot use"
      stranger = socket |> type(["steps", "0", "kind"], "person") |> type(["steps", "0", "who"], "user:#{Ash.UUID.generate()}") |> save()
      assert card(html(stranger), "a") =~ "not an active member"
      assert socket |> type(["steps", "0", "kind"], "shell") |> save() |> html() =~ "cannot be saved as it is"
      assert stored(wf).steps == [condition]
      assert {:ok, "Saved."} = socket |> type(["steps", "0", "conditions", "0", "attribute"], "company_id") |> save() |> said()
    end

    test "of the save itself is said at the top, and what was typed stays", ctx do
      socket = ctx |> open(nil) |> type(["name"], "Nightly") |> type(["trigger_kind"], "schedule") |> type(["schedule_cron"], "nightly") |> save()
      assert {:error, "Not saved: " <> _} = said(socket)
      assert html(socket) =~ ~s(value="nightly")
      saved = socket |> type(["schedule_cron"], "0 3 * * *") |> save()
      assert %{next_fire_at: %{hour: 3}} = stored(%{id: saved.assigns.workflow_id})
    end

    test "the times of a schedule are on the clock of the zone that is chosen, and the field is there for a schedule only", ctx do
      new = open(ctx, nil)
      refute html(new) =~ "schedule_time_zone"
      schedule = new |> type(["name"], "Nightly") |> type(["trigger_kind"], "schedule") |> type(["schedule_cron"], "0 3 * * *")
      assert html(schedule) =~ "The workspace&#39;s time zone"

      # Tokyo has one offset the whole year: 3:00 there is 18:00 UTC
      saved = schedule |> type(["schedule_time_zone"], "Asia/Tokyo") |> save()
      assert %{schedule_time_zone: "Asia/Tokyo", next_fire_at: %{hour: 18}} = stored(%{id: saved.assigns.workflow_id})

      forged = schedule |> type(["schedule_time_zone"], "Mars/Olympus") |> save()
      assert {:error, "Not saved: " <> _} = said(forged)
    end
  end

  describe "the runs under way" do
    test "are counted on the page and finish as the workflow was when they began", ctx do
      R.wire!()
      wf = workflow!(ctx, [step("w", "wait", %{"mode" => "for", "minutes" => 5}, [out("done", "end")])])
      refute html(open(ctx, wf)) =~ "workflow-open-runs"
      runs = for _ <- 1..2, do: R.start!(wf, R.person!(ctx.org_id))
      socket = open(ctx, wf)
      assert html(socket) =~ "2 runs of this workflow are under way."

      saved = socket |> type(["steps", "0", "amount"], "9") |> save()
      assert html(saved) =~ "2 runs of this workflow are under way."
      for run <- runs, do: assert(%{state: :waiting, definition: %{"steps" => [%{"config" => %{"minutes" => 5}}]}} = R.now(run))
      assert [%{"config" => %{"minutes" => 9}}] = stored(wf).steps
    end
  end

  describe "two people at once" do
    setup ctx do
      wf = workflow!(ctx, two())
      [first, second] = [open(ctx, wf), open(ctx, wf, :owner)]
      assert {:ok, "Saved."} = first |> type(["steps", "0", "title"], "Theirs") |> type(["name"], "Renamed") |> save() |> said()
      {:ok, wf: wf, second: second |> type(["steps", "1", "title"], "Mine") |> save()}
    end

    test "the second is told what the first changed, and what they typed is still there", ctx do
      page = html(ctx.second)
      assert page =~ "Somebody else changed this workflow"
      assert page =~ "What was changed: the name, the step &quot;Theirs&quot; was changed."
      assert page =~ "when you changed one of them, all of them become yours"
      assert page =~ ~s(value="Mine")
      assert [%{"title" => "Theirs"}, %{"title" => nil}] = stored(ctx.wf).steps
    end

    test "they load the stored version, or save over it: then only what they changed is replaced", ctx do
      loaded = send!(ctx.second, "load_theirs")
      assert html(loaded) =~ ~s(value="Theirs")
      refute html(loaded) =~ ~s(value="Mine")
      assert {:ok, "Saved."} = loaded |> type(["steps", "1", "title"], "After") |> save() |> said()

      # That was a third version, which the second person has not seen.
      again = send!(ctx.second, "save_over")
      assert html(again) =~ "Somebody else changed this workflow"
      assert [%{"title" => "Theirs"}, %{"title" => "After"}] = stored(ctx.wf).steps
      assert {:ok, "Saved."} = again |> send!("save_over") |> said()
      assert %{name: "Renamed", steps: [%{"title" => "Tell them", "config" => %{"actions" => [%{"url" => @address}]}}, %{"title" => "Mine"}]} = stored(ctx.wf)
    end

    test "a form that was sent before the stored version was shown does not bring back what was dropped", ctx do
      late = form(html(ctx.second))
      loaded = send!(ctx.second, "load_theirs")
      refute loaded |> send!("change", late) |> html() =~ ~s(value="Mine")
    end

    test "a workflow that was deleted is not made again, and the text stays", ctx do
      Ash.destroy!(stored(ctx.wf), authorize?: false)
      gone = save(ctx.second)
      assert {:error, "This workflow is not there any more" <> _} = said(gone)
      assert html(gone) =~ ~s(value="Mine")
    end
  end

  describe "a lost connection" do
    test "loses nothing: the browser sends the form again and the draft is back, with the address that is stored", ctx do
      wf = workflow!(ctx, two())
      typed = ctx |> open(wf) |> type(["steps", "0", "title"], "Typed") |> add_step("b", "ok") |> html() |> form()
      back = ctx |> open(wf) |> send!("change", typed)
      assert {:ok, "Saved."} = back |> save() |> said()
      assert [%{"title" => "Typed", "config" => %{"actions" => [%{"url" => @address}]}}, _b, _new] = stored(wf).steps
    end

    test "after somebody else saved, says so, and an address of theirs is not taken for mine", ctx do
      wf = workflow!(ctx, two())
      typed = ctx |> open(wf) |> type(["steps", "0", "title"], "Typed") |> html() |> form()
      assert {:ok, "Saved."} = ctx |> open(wf) |> type(["steps", "0", "actions", "0", "url"], "https://theirs.example.com/t0ken") |> save() |> said()

      back = ctx |> open(wf) |> send!("change", typed)
      page = html(back)
      assert page =~ "while this page had no connection"
      assert page =~ ~s(value="Typed")
      refute page =~ "theirs.example.com"

      over = send!(back, "save_over")
      assert card(html(over), "a") =~ "write the whole address"
      assert [%{"title" => "Tell them"} | _] = stored(wf).steps
      assert {:ok, "Saved."} = over |> type(["steps", "0", "actions", "0", "url"], @address) |> send!("save_over") |> said()
      assert [%{"title" => "Typed", "config" => %{"actions" => [%{"url" => @address}]}}, _b] = stored(wf).steps
    end
  end

  describe "who may" do
    test "an admin and an owner get the form; a member's and a viewer's forged events change nothing", ctx do
      wf = workflow!(ctx, two())
      posted = ctx |> open(wf) |> type(["name"], "Forged") |> html() |> form()
      held = Map.take(open(ctx, wf).assigns, [:draft, :opened, :based_on])
      params = Map.merge(posted, %{"key" => "a", "list" => "actions", "index" => "0", "after" => "a", "outcome" => "ok", "to" => "down"})

      for role <- [:viewer, :member], page = open(ctx, wf, role), event <- @events do
        assert html(page) =~ "Only an admin can change workflows"
        for part <- ["workflow-form", "hooks.example.com", "Tell them"], do: refute(html(page) =~ part)
        refused = send!(page, event, params)
        assert {:error, "Only an admin" <> _} = said(refused)
        refute html(refused) =~ "workflow-form"
        # Nor when the page of an admin is what the event finds.
        assert {:error, "Only an admin" <> _} = refused |> Map.update!(:assigns, &Map.merge(&1, held)) |> send!(event, params) |> said()
      end

      assert stored(wf).name == wf.name
      assert {:ok, "Saved."} = ctx |> open(wf) |> send!("save", posted) |> said()
      assert stored(wf).name == "Forged"
    end

    test "somebody who loses the role while the page is open saves nothing and sees no form; with the role back they go on", ctx do
      wf = workflow!(ctx, two())
      socket = ctx |> open(wf) |> type(["name"], "Late")
      posted = form(html(socket))
      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
      lost = send!(socket, "save", posted)
      refute html(lost) =~ "workflow-form"
      assert lost.assigns.draft == nil
      assert stored(wf).name == wf.name

      SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
      assert {:ok, "Saved."} = ctx |> open(wf) |> send!("save", posted) |> said()
    end

    test "a suspended person sees the refused state, and a workflow of another organisation is not found", ctx do
      wf = workflow!(ctx, two())
      other = R.workflow!(Ash.UUID.generate(), nil, two("Foreign"))
      page = html(open(ctx, other))
      assert page =~ "Workflow not found"
      refute page =~ "Foreign"
      for id <- ["not-an-id", Ash.UUID.generate()], do: assert(html(open(ctx, %{id: id})) =~ "Workflow not found")

      socket = open(ctx, wf)
      SpineAccounts.suspend!(ctx.admin, ctx.org_id)
      refused = send!(socket, "save", form(html(socket)))
      assert html(refused) =~ ~s(id="actor-denied")
      refute html(refused) =~ "Tell them"
    end
  end

  describe "the source of the page" do
    test "has no protected field, no stored address and no stored setting of a kind of the app", ctx do
      steps = [
        actions("a", [%{"kind" => "webhook", "url" => @address, "include" => ["id"]}, %{"kind" => "no_kind_any_more", "token" => "s3cret"}], "c"),
        step("c", "condition", %{"conditions" => [%{"attribute" => "id", "op" => "not_nil", "values" => []}]}, [out("true", "w"), out("false", "end")]),
        step("w", "wait", %{"mode" => "until", "attribute" => "updated_at"}, [out("done", "end")])
      ]

      wf = workflow!(ctx, [actions("a", [], "c") | tl(steps)])
      # Stored by an earlier release: a kind and a field that a save refuses today.
      old = steps |> put_in([Access.at(1), "config", "conditions", Access.at(0), "attribute"], "full_name")
      put_steps!(wf, old)
      socket = open(ctx, wf)
      page = html(socket)
      for secret <- ["s3cret", "full_name", "emails", "phones", "webhook_secret"], do: refute(page =~ secret, secret)
      assert page =~ ~s(value="company_id") and page =~ "Not available any more"
      assert page =~ "Also stored, and kept: Token."
      refute_vault_token(page)

      # What is not shown is still what is stored.
      assert {:ok, "Saved."} = socket |> type(["name"], "Other") |> save() |> said()
      assert stored(wf).steps == old
    end

    test "names the members clear for the organisation and masked for an operator", ctx do
      people = fn plane ->
        mount = build_mount(:automation, plane: plane, target_org_id: ctx.org_id)
        mount = %{mount | labels: Map.merge(mount.labels || %{}, %{identity_namespace: Samen.WebTest.Operator})}
        pick = Reads.pickers(mount, Mount.scope(mount, ctx.org_id))
        assigns = %{__changed__: nil, id: "who", name: "who", label: "Who", type: "select", options: pick.people, value: "", prompt: nil, hint: nil, wide: false, invalid: false, rest: %{}}
        {pick, assigns |> Samen.Web.Automation.EditorCard.field() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()}
      end

      {pick, clear} = people.(:tenant)
      assert clear =~ ctx.member.email
      assert "user:#{ctx.ids.member}" in Enum.map(pick.people, &elem(&1, 1))
      {pick, masked} = people.(:operator)
      assert length(pick.people) >= 3
      emails = Enum.map([:owner, :admin, :member], &ctx[&1].email)
      assert_masked_dom!(masked, emails)
      refute_vault_token(masked)
      assert_raise ExUnit.AssertionError, fn -> assert_masked_dom!(clear, emails) end
    end

    test "offers nothing of a suite that is off: no event of its records, and no email without its Outreach; CONTROL: on, both", ctx do
      alias Samen.Web.AutomationEditorLiveTest.StandIn
      before = Application.fetch_env!(:samen_core, :host_domains)

      on_exit(fn ->
        Application.put_env(:samen_core, :host_domains, before)
        Application.delete_env(:samen_core, Samen.Suites)
      end)

      Application.put_env(:samen_core, :host_domains, [StandIn])
      mount = build_mount(:automation, target_org_id: ctx.org_id)
      pick = fn -> mount |> Reads.pickers(Mount.scope(mount, ctx.org_id)) |> Reads.pick_fields(@person) end
      assert %{resources: [own], emails?: true} = pick.()
      assert own == inspect(StandIn.Row)
      assert "enqueue_reminder" in pick.().kinds

      Application.put_env(:samen_core, Samen.Suites, off: [:outreach])
      assert %{resources: [], emails?: false, replies?: false} = pick.()
    end

    test "offers a member who left no more, and says so of a step that names them", ctx do
      wf = workflow!(ctx, [step("ask", "person", %{"user_id" => ctx.ids.member}, [out("yes", "end")])])
      assert html(open(ctx, wf)) =~ ctx.member.email
      SpineAccounts.suspend!(ctx.member, ctx.org_id)
      socket = open(ctx, wf)
      refute html(socket) =~ ctx.member.email
      assert html(socket) =~ "Not available any more"
      assert socket |> type(["steps", "0", "title"], "x") |> save() |> html() =~ "not an active member"
    end
  end

  describe "a keyboard and a screen reader" do
    setup ctx do
      steps = [
        actions("a", [%{"kind" => "mutate_record", "mode" => "update", "attrs" => %{"x" => "y"}}], "c"),
        step("c", "condition", %{"conditions" => [%{"attribute" => "id", "op" => "in", "values" => ["1"]}]}, [out("true", "p"), out("false", "w")]),
        step("p", "person", %{"role" => "admin", "timeout_minutes" => 5}, [out("yes", "end"), out("no", "end"), out("timeout", "end")]),
        step("w", "wait", %{"mode" => "event", "event" => "updated", "timeout_minutes" => 5}, [out("done", "u"), out("timeout", "end")]),
        step("u", "wait", %{"mode" => "for", "minutes" => 5}, [out("done", "end")])
      ]

      # No resource of the test host sends events, so a save would refuse the wait for one.
      {:ok, wf: ctx |> workflow!(two(), %{conditions: [%{"attribute" => "id", "op" => "not_nil", "values" => []}]}) |> put_steps!(steps)}
    end

    test "reach everything: each field has its label, each button its own name, and nothing is dragged", ctx do
      page = html(open(ctx, ctx.wf))
      fields = for [tag] <- Regex.scan(~r/<(?:input|select|textarea)[^>]*>/, page), not (tag =~ ~s(type="hidden")), [_, id] <- Regex.scan(~r/ id="([^"]*)"/, tag), do: id
      assert length(fields) > 25
      for id <- fields, id != "samen-nav-toggle", do: assert(page =~ ~s(for="#{id}"), "#{id} has no label")

      names = for [_, name] <- Regex.scan(~r/<button[^>]* aria-label="([^"]*)"/, page), do: name
      assert length(names) > 15
      assert Enum.uniq(names) == names
      ids = for [_, id] <- Regex.scan(~r/ id="([^"]*)"/, page), do: id
      assert ids -- Enum.uniq(ids) == []
      for part <- ["draggable", "phx-hook", "onclick"], do: refute(page =~ part)
      # Each step says where it is reached from, so the branches can be followed without a picture.
      assert card(page, "p") =~ "Comes from step 2 (when all conditions match)."
    end

    test "are taken to where something was added, moved or removed, and to the refusal", ctx do
      focus = fn page -> for [_, id] <- Regex.scan(~r/id="([^"]*)"[^>]*tabindex="-1"[^>]*phx-mounted/, page), do: id end
      socket = open(ctx, ctx.wf)
      assert focus.(html(socket)) == []

      for {event, params, key} <- [
            {"add_step", %{"after" => "a", "outcome" => "ok"}, "s1"},
            {"move_step", %{"key" => "c", "to" => "up"}, "c"},
            {"add_row", %{"key" => "a", "list" => "actions"}, "a"},
            {"remove_row", %{"key" => "a", "list" => "actions", "index" => "0"}, "a"}
          ] do
        page = html(send!(socket, event, params))
        assert ["here-" <> _] = ids = focus.(page)
        assert card(page, key) =~ hd(ids)
      end

      removed = send!(socket, "remove_step", %{"key" => "c"})
      assert ["here-" <> turn] = focus.(html(removed))
      assert html(removed) =~ "Step 2: Condition was removed."
      # A second change of the same kind takes the focus again.
      assert ["here-" <> next] = removed |> send!("remove_step", %{"key" => "p"}) |> html() |> focus.()
      assert next != turn
      assert ["workflow-problems-" <> _] = removed |> save() |> html() |> focus.()
      assert ["editor-said-" <> _] = socket |> save() |> html() |> focus.()
    end
  end

  test "an event that names nothing on the page changes nothing", ctx do
    socket = open(ctx, workflow!(ctx, two()))

    for {event, params} <- [
          {"add_step", %{"after" => "x", "outcome" => "ok"}},
          {"add_step", %{}},
          {"remove_step", %{"key" => "x"}},
          {"remove_step", %{}},
          {"move_step", %{"key" => "a", "to" => "up"}},
          {"add_row", %{"key" => "a", "list" => "steps"}},
          {"remove_row", %{"key" => "a", "list" => "actions", "index" => "x"}},
          {"save_over", %{}},
          {"load_theirs", %{}}
        ] do
      after_event = send!(socket, event, params)
      assert {:error, "That is not on this page any more" <> _} = said(after_event)
      assert after_event.assigns.draft == socket.assigns.draft
    end

    assert send!(socket, "change", %{"w" => "x"}).assigns.draft == socket.assigns.draft
    assert send!(socket, "change", %{"w" => %{"base" => %{"a" => "b"}, "name" => "x"}}).assigns.draft == socket.assigns.draft
    assert html(send!(socket, "remove_step", %{"key" => "a"}) |> send!("remove_step", %{"key" => "b"})) =~ "A workflow has at least one step."
  end

  test "the routes of the builder serve the editor, so an app changes nothing" do
    routes = Samen.Web.Router.__routes__(:automation, "/automation")
    assert {"/automation/new", EditorLive} in routes
    assert {"/automation/edit/:id", EditorLive} in routes
  end
end
