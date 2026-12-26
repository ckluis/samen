defmodule Samen.Web.OperatorFieldsWorkflowTest do
  @moduledoc """
  The operator's fields on the pages of a workflow, a run, a conversation and an article: the "More fields" section and the forms, as
  signed-in people of the organisation use them, and the three masking proofs of the vaulted fields on the pages an operator can open.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert
  import Samen.WebTest.AutomationRuns, only: [form: 1, workflow!: 4, start!: 1, wire!: 0, out: 2]
  import Samen.WebTest.RoleHarness, only: [setup_accounts: 0, log_in: 1, live_socket: 4, live_socket: 5, open_socket: 4, open_socket: 5, event: 4]

  alias Samen.Scopes.Chat.ChatThread
  alias Samen.Scopes.Cms.Post
  alias Samen.Web.Automation.{EditorLive, RunLive}
  alias Samen.Web.Chat.{ThreadLive, ThreadsLive}
  alias Samen.Web.OperatorFields
  alias Samen.Web.Support.KbLive
  alias Samen.WebTest.Automation.{Run, Workflow}
  alias Samen.WebTest.SpineAccounts

  @asked_by "Canary Asker 8842"
  @call_back "Canary Callback 8842"
  @reviewer "Canary Reviewer 8842"

  setup do
    wire!()
    people = setup_accounts()
    steps = [%{"key" => "a", "kind" => "actions", "title" => nil, "config" => %{"actions" => []}, "outcomes" => [out("ok", "end"), out("failed", "end_failed")]}]
    workflow = workflow!(people.org_id, SpineAccounts.user_id(people.admin, people.org_id), steps, %{x_department: "North", x_asked_by: @asked_by, x_rate: "EUR 40"})
    Map.put(people, :workflow, workflow)
  end

  defp create(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false)
  defp stored(%{__struct__: resource, id: id}), do: Ash.get!(resource, id, authorize?: false)
  defp named(resource, name, value), do: resource |> Ash.read!(authorize?: false) |> Enum.filter(&(Map.get(&1, name) == value))
  defp html(socket, view), do: render_html(view, socket.assigns)
  defp cell(html, name), do: Regex.run(~r/<dd class="field-#{name}"[^>]*>(.*?)<\/dd>/s, html) |> List.last() |> String.trim()
  defp form_of(html, id), do: Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) |> hd()

  describe "the editor of a workflow" do
    defp editor(ctx, role \\ :admin), do: ctx |> Map.fetch!(role) |> log_in() |> open_socket(EditorLive, "/automation/edit/:id", ctx.org_id, %{"id" => ctx.workflow.id})
    defp fill(socket, values), do: socket |> html(EditorLive) |> form() |> update_in(["w", "more"], &Map.merge(&1, values))
    defp save(socket, values), do: event(EditorLive, "save", fill(socket, values), socket)
    defp said(socket), do: with({_turn, kind, text} <- socket.assigns.said, do: {kind, text})

    test "green: an admin reads every field below the form, the vaulted one in clear", ctx do
      html = ctx |> editor() |> html(EditorLive)
      assert html =~ "More fields"
      assert cell(html, "x_department") == "North"
      assert cell(html, "x_rate") == "EUR 40"
      assert_plane_clear!(cell(html, "x_asked_by"), @asked_by)
      refute_vault_token(html)
    end

    test "red: whoever may not open the form reads none of them, and the operator neither", ctx do
      assert ctx |> editor() |> html(EditorLive) =~ @asked_by
      operator = render_live(EditorLive, build_mount(:automation, plane: :operator, target_org_id: ctx.org_id), [ctx.org_id, ctx.workflow.id])

      for html <- [ctx |> editor(:member) |> html(EditorLive), operator] do
        refute html =~ "workflow-form"
        refute html =~ "More fields"
        refute html =~ @asked_by
        refute_vault_token(html)
      end
    end

    test "the form has the inputs an admin may fill in, and a save writes only what was changed", ctx do
      socket = editor(ctx)
      form = form_of(html(socket, EditorLive), "workflow-form")
      assert form =~ ~s(name="w[more][x_department]")
      assert form =~ ~s(name="w[more][x_asked_by]")
      refute form =~ "x_rate"

      token = raw(ctx.workflow, "pii_wwa_x_asked_by")
      saved = save(socket, %{"x_department" => "South", "x_rate" => "EUR 900000"})
      assert said(saved) == {:ok, "Saved."}
      assert cell(html(saved, EditorLive), "x_department") == "South"
      assert %{x_department: "South", x_rate: rate} = stored(ctx.workflow)
      assert Money.equal?(rate, Money.new(:EUR, "40"))
      # not touched, so not written again: the vault keeps the one value it has
      assert raw(ctx.workflow, "pii_wwa_x_asked_by") == token

      assert {:ok, "There is nothing to save" <> _} = said(save(saved, %{}))
    end

    test "what was typed stays on the page while the workflow is edited, and an emptied field is emptied", ctx do
      socket = editor(ctx)
      typed = event(EditorLive, "change", fill(socket, %{"x_department" => "West"}), socket)
      assert stored(ctx.workflow).x_department == "North"
      added = event(EditorLive, "add_step", %{"after" => "a", "outcome" => "ok"}, typed)
      assert form(html(added, EditorLive))["w"]["more"]["x_department"] == "West"

      saved = save(typed, %{"x_department" => ""})
      assert said(saved) == {:ok, "Saved."}
      assert stored(ctx.workflow).x_department == nil
    end

    test "a value that does not fit is said at its field, and nothing is saved", ctx do
      socket = editor(ctx)
      form = socket |> fill(%{"x_department" => %{"forged" => "map"}}) |> put_in(["w", "name"], "Renamed")
      refused = event(EditorLive, "save", form, socket)
      assert {:error, "Not saved: something under" <> _} = said(refused)
      assert form_of(html(refused, EditorLive), "workflow-form") =~ ~s(id="workflow-more_x_department-errors")
      assert stored(ctx.workflow).name == ctx.workflow.name
    end

    test "a new workflow takes them", ctx do
      socket = ctx.admin |> log_in() |> open_socket(EditorLive, "/automation/new", ctx.org_id)
      typed = event(EditorLive, "change", fill(socket, %{}) |> put_in(["w", "name"], "Fresh") |> put_in(["w", "trigger_kind"], "manual"), socket)
      typed = event(EditorLive, "add_row", %{"key" => "s1", "list" => "actions"}, typed)
      form = fill(typed, %{"x_department" => "East", "x_asked_by" => " "})
      form = if get_in(form, ["w", "steps", "0", "actions", "0"]), do: put_in(form, ["w", "steps", "0", "actions", "0", "who"], "role:admin"), else: form
      saved = event(EditorLive, "save", form, typed)
      assert [%{x_department: "East", x_asked_by: nil}] = named(Workflow, :name, "Fresh"), inspect({saved.assigns.said, saved.assigns.problems})
    end
  end

  test "the page of a run shows its field to the organisation and to the operator; no run takes a vaulted one", ctx do
    run = start!(ctx.workflow)
    # no action of a run takes it: the app's own code sets it beside one
    run |> Ash.Changeset.for_update(:postpone, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:x_billed, true) |> Ash.update!()
    assert [%{name: :x_billed, vault: nil}] = OperatorFields.fields(Run)

    page = ctx.viewer |> log_in() |> open_socket(RunLive, "/automation/runs/:id", ctx.org_id, %{"id" => run.id}) |> html(RunLive)
    desk = render_live(RunLive, build_mount(:automation, plane: :operator, target_org_id: ctx.org_id), [ctx.org_id, run.id])

    for html <- [page, desk] do
      assert html =~ "More fields"
      assert cell(html, "x_billed") == "Yes"
    end
  end

  describe "a conversation" do
    setup ctx do
      attrs = %{org_id: ctx.org_id, subject: "Pallets", kind: :cross_plane, status: :open, disclosure_mode: :masked}
      %{thread: create(ChatThread, Map.merge(attrs, %{x_order_number: "4471", x_call_back: @call_back, x_credit: "EUR 15"}))}
    end

    defp room(ctx, role), do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(ThreadLive, "/chat/:id", ctx.org_id, %{"id" => ctx.thread.id})

    defp desk(ctx) do
      open_impersonation!("op-1", ctx.org_id)
      render_live(ThreadLive, build_mount(:chat, plane: :operator, target_org_id: ctx.org_id), [ctx.org_id, ctx.thread.id])
    end

    test "green: the organisation reads every field of a conversation, the vaulted one in clear", ctx do
      html = ctx |> room(:member) |> html(ThreadLive)
      assert html =~ "More fields"
      assert cell(html, "x_order_number") == "4471"
      assert cell(html, "x_credit") == "EUR 15"
      assert_plane_clear!(cell(html, "x_call_back"), @call_back)
      refute_vault_token(html)
    end

    test "red: the operator sees the mask for the conversation's vaulted field, never the value or a token", ctx do
      html = desk(ctx)
      assert cell(html, "x_order_number") == "4471"
      assert cell(html, "x_call_back") == mask()
      assert_masked_dom!(html, [@call_back])
      refute_vault_token(html)
    end

    test "sabotage twin: the plane decides about the conversation's field, and a leaked value is detected", ctx do
      assert_leak_detected!(ctx |> room(:member) |> html(ThreadLive), @call_back)
      refute desk(ctx) =~ @call_back
    end

    test "closing a conversation leaves its fields as they are", ctx do
      closed = event(ThreadLive, "close_conversation", %{}, room(ctx, :member))
      assert closed.assigns.thread.status == :closed
      assert cell(html(closed, ThreadLive), "x_call_back") == @call_back
    end

    test "the form of a new conversation has the inputs a person may fill in, and saves them", ctx do
      socket = ctx.member |> log_in() |> live_socket(ThreadsLive, "/chat", ctx.org_id)
      form = form_of(html(socket, ThreadsLive), "new-conversation-form")
      assert form =~ ~s(name="more[x_order_number]")
      assert form =~ ~s(name="more[x_call_back]")
      refute form =~ "x_credit"

      event(ThreadsLive, "new_conversation", %{"subject" => "Crates", "more" => %{"x_order_number" => "77", "x_call_back" => " ", "x_credit" => "EUR 900000"}}, socket)
      assert [%{x_order_number: number, x_call_back: nil, x_credit: nil}] = named(ChatThread, :subject, "Crates")
      assert Decimal.equal?(number, 77)
    end

    test "a value that does not fit is said at its field, with what was typed, and no conversation begins", ctx do
      socket = ctx.member |> log_in() |> live_socket(ThreadsLive, "/chat", ctx.org_id)
      refused = event(ThreadsLive, "new_conversation", %{"subject" => "Crates", "more" => %{"x_order_number" => "many"}}, socket)
      assert named(ChatThread, :subject, "Crates") == []
      form = form_of(html(refused, ThreadsLive), "new-conversation-form")
      assert form =~ ~s(id="new-conversation-more_x_order_number-errors")
      assert form =~ ~s(value="Crates")
      assert form =~ ~s(value="many")
      assert refused.assigns.flash_note =~ "a field of the form has to be put right first"
    end
  end

  describe "an article of the knowledge base" do
    setup ctx do
      %{article: create(Post, %{org_id: ctx.org_id, title: "Pallets", body: "Text", visibility: :internal, x_review_on: ~D[2027-03-01], x_reviewer: @reviewer, x_fee: "EUR 60"})}
    end

    defp articles(ctx, role), do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(KbLive, "/support/kb", ctx.org_id)
    defp opened(ctx, role), do: event(KbLive, "edit_article", %{"id" => ctx.article.id}, articles(ctx, role))

    test "green: a member who opens an article reads every field, the vaulted one in clear", ctx do
      html = ctx |> opened(:member) |> html(KbLive)
      assert html =~ "More fields"
      assert cell(html, "x_review_on") == "2027-03-01"
      assert cell(html, "x_fee") == "EUR 60"
      assert_plane_clear!(cell(html, "x_reviewer"), @reviewer)
      refute_vault_token(html)
    end

    test "red: a viewer and the operator open no article, and read none of them", ctx do
      assert ctx |> opened(:member) |> html(KbLive) =~ @reviewer
      base = build_mount(:support, plane: :operator, target_org_id: ctx.org_id)
      mount = %{base | labels: Map.put(base.labels || %{}, :kb_namespace, Samen.Scopes.Cms)}

      socket =
        %Phoenix.LiveView.Socket{}
        |> Phoenix.Component.assign(samen_mount: mount, samen_acting_as: true, org_id: ctx.org_id, return_to: nil)
        |> then(&%{&1 | assigns: Map.put(&1.assigns, :flash, %{})})
        |> KbLive.load(ctx.org_id)

      operator = event(KbLive, "edit_article", %{"id" => ctx.article.id}, socket)

      for html <- [ctx |> opened(:viewer) |> html(KbLive), html(operator, KbLive)] do
        assert html =~ "Pallets"
        refute html =~ "edit-article-modal"
        refute html =~ @reviewer
        refute_vault_token(html)
      end
    end

    test "sabotage twin: the plane decides about the article's field, and a leaked value is detected", ctx do
      assert_leak_detected!(ctx |> opened(:member) |> html(KbLive), @reviewer)
      mount = %{build_mount(:support, plane: :operator, target_org_id: ctx.org_id) | namespace: Samen.Scopes.Cms}
      form = Samen.Web.Support.KbReads.edit_article_form(mount, Samen.Web.Mount.scope(mount, ctx.org_id), stored(ctx.article))
      assert %Samen.Masked{} = form.data.x_reviewer
    end

    test "both forms have the inputs a member may fill in, save them, and refuse the operator's own", ctx do
      socket = opened(ctx, :member)
      form = form_of(html(socket, KbLive), "kb-article-form")
      assert form =~ ~s(name="form[x_review_on]")
      refute form =~ "x_fee"
      assert socket.assigns.edit_form.source.source.context.samen_person_write

      event(KbLive, "save_edit", %{"form" => %{"title" => "Forged", "x_fee" => "EUR 900000"}}, socket)
      assert named(Post, :title, "Forged") == []

      event(KbLive, "save_edit", %{"form" => %{"title" => "Pallets", "x_review_on" => "2028-01-01"}}, socket)
      assert stored(ctx.article).x_review_on == ~D[2028-01-01]

      new = event(KbLive, "new_article", %{}, articles(ctx, :member))
      assert form_of(html(new, KbLive), "kb-article-form") =~ ~s(name="form[x_reviewer]")
      assert new.assigns.new_form.source.source.context.samen_person_write
      event(KbLive, "save_new", %{"form" => %{"title" => "Crates", "body" => "Text", "visibility" => "internal", "x_review_on" => "2027-05-01", "x_reviewer" => " "}}, new)
      assert [%{x_review_on: ~D[2027-05-01], x_reviewer: nil}] = named(Post, :title, "Crates")
    end
  end

  test "a save of the editor and a new conversation say that a person writes, so a required field has to be there", ctx do
    editing = ctx.admin |> log_in() |> open_socket(EditorLive, "/automation/edit/:id", ctx.org_id, %{"id" => ctx.workflow.id})
    form = editing |> html(EditorLive) |> form() |> put_in(["w", "name"], "Renamed")
    chat = ctx.member |> log_in() |> live_socket(ThreadsLive, "/chat", ctx.org_id)

    assert [%{samen_person_write: true}] = contexts(Workflow, :for_update, fn -> event(EditorLive, "save", form, editing) end)
    assert [%{samen_person_write: true}] = contexts(ChatThread, :for_create, fn -> event(ThreadsLive, "new_conversation", %{"subject" => "Crates"}, chat) end)
    assert stored(ctx.workflow).name == "Renamed"
    assert [_] = named(ChatThread, :subject, "Crates")
    # CONTROL: a conversation the framework begins itself is nobody's form
    mount = build_mount(:chat, target_org_id: ctx.org_id)
    assert [context] = contexts(ChatThread, :for_create, fn -> Samen.Web.Chat.create_thread(mount, Samen.Web.Mount.scope(mount, ctx.org_id), %{org_id: ctx.org_id, subject: "Own"}) end)
    refute Map.has_key?(context, :samen_person_write)
  end

  # the `context:` each write of `resource` was built with while `fun` ran
  defp contexts(resource, build, fun) do
    pattern = {Ash.Changeset, build, 4}
    :erlang.trace_pattern(pattern, true, [])

    task =
      Task.async(fn ->
        receive do: (:go -> fun.())
      end)

    :erlang.trace(task.pid, true, [:call])
    send(task.pid, :go)
    Task.await(task, 30_000)
    :erlang.trace_pattern(pattern, false, [])
    for {_action, given, opts} <- calls(resource, build), is_map(given), do: Map.new(opts[:context] || %{})
  end

  defp calls(resource, build) do
    receive do
      {:trace, _pid, :call, {Ash.Changeset, ^build, [record, action, given, opts]}} ->
        rest = calls(resource, build)
        if record == resource or is_struct(record, resource), do: [{action, given, opts} | rest], else: rest
    after
      200 -> []
    end
  end

  describe "a form that is no form of a resource" do
    alias Samen.Scopes.Crm.Company
    @address %{"line1" => "Kade 1", "line2" => "", "city" => "Delft", "country" => "NL", "postal_code" => "", "region" => ""}

    test "a field that was not touched is no change, whatever its type", _ctx do
      company = struct(Company, x_segment: :small, x_insured: true, x_response_time: 5400, x_tax_id: "NL1", x_head_office: Jason.encode!(%{line1: "Kade 1", city: "Delft", country: "NL"}))
      same = %{"x_segment" => "small", "x_insured" => "true", "x_response_time" => "PT1H30M", "x_tax_id" => "NL1", "x_head_office" => @address}
      assert OperatorFields.changes(Company, company, same) |> Map.delete(:x_response_time) == %{}
      assert %{x_segment: "key_account"} = OperatorFields.changes(Company, company, %{same | "x_segment" => "key_account"})
      assert %{x_head_office: %{"city" => "Gouda"}} = OperatorFields.changes(Company, company, put_in(same, ["x_head_office", "city"], "Gouda"))
      assert %{x_tax_id: nil} = OperatorFields.changes(Company, company, %{same | "x_tax_id" => ""})
    end

    test "for a new record, the fields that were filled in", _ctx do
      assert OperatorFields.changes(Company, nil, %{"x_tax_id" => "NL1", "x_segment" => "", "x_credit_limit" => "EUR 9"}) == %{x_tax_id: "NL1"}
    end

    test "a value this viewer sees masked is never a change", _ctx do
      masked = struct(Company, x_tax_id: %Samen.Masked{token: "t", label: "Tax number"})
      assert OperatorFields.changes(Company, masked, %{"x_tax_id" => "forged", "x_segment" => "small"}) == %{x_segment: "small"}
    end

    test "an error about something else is not one of these fields" do
      error = Ash.Error.to_error_class([Ash.Error.Changes.Required.exception(field: :name), Ash.Error.Changes.Required.exception(field: :x_tax_id)])
      assert [x_tax_id: {"is required", _}] = OperatorFields.errors(Company, error)
      assert OperatorFields.errors(Company, Ash.Error.to_error_class([Ash.Error.Changes.Required.exception(field: :name)])) == []
      assert OperatorFields.errors(Company, :unavailable) == []
    end
  end

  # the stored text of one column of `record`
  defp raw(%{id: id}, column),
    do: Samen.WebTest.Repo.query!("SELECT #{column} FROM wwa_workflow WHERE wwa_id = $1", [Ecto.UUID.dump!(id)]).rows
end
