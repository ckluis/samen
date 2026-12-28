defmodule Samen.Web.AutomationDraftTest do
  @moduledoc """
  The draft of the workflow editor (ADR-061 §6): what was opened comes back as it is stored, a change changes that and nothing
  else, the steps are built, changed and removed, and every refusal is worded at its step.
  """
  use Samen.WebTest.DataCase, async: false
  use ExUnitProperties

  alias Samen.Automation.Steps
  alias Samen.Web.Automation.{ActionForm, Draft, Problems}
  alias Samen.WebTest.Automation.Workflow

  @person "Samen.Scopes.Crm.Person"

  defp out(key, to, more \\ %{}), do: Map.merge(%{"key" => key, "label" => nil, "to" => to}, more)
  defp step(key, kind, config, outcomes, title \\ nil), do: %{"key" => key, "kind" => kind, "title" => title, "config" => config, "outcomes" => outcomes}
  defp actions(key, actions, to \\ "end"), do: step(key, "actions", %{"actions" => actions}, [out("ok", to), out("failed", "end_failed")])
  defp stepped(steps, attrs \\ %{}), do: struct!(%Workflow{name: "wf", status: :active, trigger_kind: :manual, conditions: [], steps: steps}, attrs)

  # A workflow whose one step does these actions.
  defp listed(actions, attrs \\ %{}) do
    {:ok, step} = Steps.from_actions(actions)
    stepped([step], attrs)
  end

  @webhook %{"kind" => "webhook", "url" => "https://hooks.example.com/in?key=s3cret", "include" => ["id"], "retries" => 3}

  # One of everything: every kind, every mode, values that are no texts, settings the form has no field for, other orders.
  defp everything do
    stepped(
      [
        actions("s1", [@webhook, %{"kind" => "notify", "body" => "hi"}, %{"kind" => "gone_kind", "level" => %{"a" => 1}}], "check"),
        step("check", "condition", %{"conditions" => [%{"attribute" => "company_id", "op" => "in", "values" => [1, "two, three", true]}, %{"attribute" => "id", "values" => []}]}, [out("false", "end"), out("true", "w1")], "  Is it big? "),
        step("w1", "wait", %{"mode" => "for", "minutes" => 90}, [out("done", "w2")]),
        step("w2", "wait", %{"mode" => "until", "attribute" => "updated_at"}, [out("done", "w3")]),
        step("w3", "wait", %{"mode" => "event", "event" => "destroyed", "timeout_minutes" => 2880}, [out("timeout", "ask"), out("done", "end")]),
        step("ask", "person", %{"role" => "admin", "timeout_minutes" => 60}, [out("yes", "named", %{"second_person" => true}), out("timeout", "end_failed"), out("no", "end", %{"label" => "Not now", "second_person" => false})]),
        step("named", "person", %{"user_id" => "9b2f7f0e-3a51-4c7e-8d0e-0f6f5a3b1c11"}, [out("fine", "end", %{"label" => "Fine"})])
      ],
      %{resource_key: @person, conditions: [%{"attribute" => "company_id", "op" => "not_nil", "values" => []}], event: :updated, name: " spaces ", trigger_kind: :resource_event}
    )
  end

  # The draft as a browser posts it back: every list by number, with the marker of a list that is shown.
  defp posted(draft) do
    rows = fn list, row -> list |> Enum.with_index() |> Map.new(fn {item, at} -> {to_string(at), row.(item)} end) |> Map.put("_", "") end

    draft
    |> Map.update!("conditions", &rows.(&1, fn row -> row end))
    |> Map.update!("steps", &rows.(&1, fn card -> Enum.reduce(["conditions", "actions", "choices"], card, fn list, card -> Map.update!(card, list, fn items -> rows.(items, fn row -> row end) end) end) end))
  end

  defp edit(draft, path, value), do: Draft.from_params(draft, posted(draft) |> put_in(path, value))

  defp done({:ok, draft}), do: draft
  defp keys(draft), do: Enum.map(draft["steps"], & &1["key"])
  defp goes(draft, key), do: draft |> Draft.step(key) |> Draft.outcomes() |> Map.new()
  defp problems(draft, opened), do: Problems.of(draft, opened)
  defp at(problems, key), do: for(%{step: ^key, message: message} <- problems, do: message)

  describe "a workflow that is opened and saved without a change" do
    test "writes nothing, and its steps are what is stored; one changed field is written alone" do
      for workflow <- [everything(), listed([@webhook]), listed([]), listed(List.duplicate(@webhook, 10)), listed([], %{trigger_kind: :schedule, schedule_cron: "0 3 * * *"})] do
        {draft, opened} = Draft.open(workflow)
        assert Draft.built(draft, opened)["steps"] == workflow.steps
        assert Draft.attrs(draft, opened) == %{}
        assert draft |> Draft.from_params(posted(draft)) |> Draft.attrs(opened) == %{}
        assert draft |> edit(["name"], " new name ") |> Draft.attrs(opened) == %{name: "new name"}
      end
    end

    test "a schedule without a time zone shows UTC, which is how it is read, and writes a zone only when one is chosen" do
      {draft, opened} = Draft.open(listed([], %{trigger_kind: :schedule, schedule_cron: "0 3 * * *", schedule_time_zone: nil}))
      assert draft["schedule_time_zone"] == "Etc/UTC"
      assert Draft.attrs(draft, opened) == %{}
      assert draft |> edit(["schedule_time_zone"], "Europe/Amsterdam") |> Draft.attrs(opened) == %{schedule_time_zone: "Europe/Amsterdam"}

      # one that has a zone shows it, and a workflow that starts otherwise has none
      assert {%{"schedule_time_zone" => "Asia/Tokyo"}, _} = Draft.open(listed([], %{trigger_kind: :schedule, schedule_cron: "0 3 * * *", schedule_time_zone: "Asia/Tokyo"}))
      assert {%{"schedule_time_zone" => none}, _} = Draft.open(listed([@webhook]))
      assert none in [nil, ""]
    end

    test "one with a changed action is written with everything else as it was" do
      {draft, opened} = Draft.open(listed([@webhook, %{"kind" => "add_tag", "tag" => "late"}]))
      assert %{steps: [step]} = attrs = draft |> edit(["steps", "0", "actions", "1", "tag"], "early") |> Draft.attrs(opened)
      assert map_size(attrs) == 1
      assert step == actions("s1", [@webhook, %{"kind" => "add_tag", "tag" => "early"}])
    end

    property "any values of conditions and settings come back" do
      scalar = one_of([integer(), boolean(), string(:printable, max_length: 12), constant("a\nb"), constant("")])

      check all values <- list_of(scalar, max_length: 4),
                attrs <- map_of(string(?a..?z, min_length: 1, max_length: 5), scalar, max_length: 3),
                minutes <- integer(1..525_600),
                title <- one_of([constant(nil), string(:printable, max_length: 20)]) do
        steps = [
          actions("a", [%{"kind" => "mutate_record", "mode" => "update", "attrs" => attrs}], "b"),
          step("b", "condition", %{"conditions" => [%{"attribute" => "id", "op" => "in", "values" => values}]}, [out("true", "c"), out("false", "end")], title),
          step("c", "wait", %{"mode" => "for", "minutes" => minutes}, [out("done", "end")])
        ]

        {draft, opened} = Draft.open(stepped(steps))
        assert draft |> Draft.from_params(posted(draft)) |> Draft.built(opened) |> Map.fetch!("steps") == steps
      end
    end
  end

  describe "a change to one setting" do
    setup do
      {draft, opened} = Draft.open(everything())
      {:ok, draft: draft, opened: opened, stored: opened.steps}
    end

    defp steps_after(ctx, path, value), do: ctx.draft |> edit(["steps" | path], value) |> Draft.attrs(ctx.opened) |> Map.fetch!(:steps)

    test "keeps the settings beside it, also those the form has no field for", ctx do
      assert [%{"config" => %{"actions" => [webhook | rest]}} | others] = steps_after(ctx, ["0", "actions", "0", "include"], "id, company_id")
      assert webhook == %{@webhook | "include" => ["id", "company_id"]}
      assert rest == tl(hd(ctx.stored)["config"]["actions"])
      assert others == tl(ctx.stored)
    end

    test "keeps the values of a condition that are no texts", ctx do
      condition = fn steps -> hd(Enum.at(steps, 1)["config"]["conditions"]) end
      assert condition.(steps_after(ctx, ["1", "conditions", "0", "op"], "not_in")) == %{"attribute" => "company_id", "op" => "not_in", "values" => [1, "two, three", true]}
      assert condition.(steps_after(ctx, ["1", "conditions", "0", "values"], "1\r\nfour\r\n")) == %{"attribute" => "company_id", "op" => "in", "values" => [1, "four"]}
      assert condition.(steps_after(ctx, ["1", "conditions", "0", "op"], "is_nil"))["values"] == []
    end

    test "of a length of time counts in its unit, and what is no number is passed on to be refused", ctx do
      config = fn steps, at -> Enum.at(steps, at)["config"] end
      assert config.(steps_after(ctx, ["2", "unit"], "days"), 2)["minutes"] == 90 * 1440
      assert config.(steps_after(ctx, ["2", "amount"], "soon"), 2)["minutes"] == "soon"
      assert config.(steps_after(ctx, ["2", "amount"], ""), 2)["minutes"] == ""
      assert config.(steps_after(ctx, ["4", "amount"], "3"), 4)["timeout_minutes"] == 3 * 1440
    end

    test "of a decision changes who, the time limit, and its way out with it", ctx do
      ask = fn steps -> Enum.at(steps, 5) end
      assert ask.(steps_after(ctx, ["5", "who"], "role:owner"))["config"] == %{"role" => "owner", "timeout_minutes" => 60}
      assert ask.(steps_after(ctx, ["5", "who"], "user:u1"))["config"] == %{"user_id" => "u1", "timeout_minutes" => 60}

      unlimited = ask.(steps_after(ctx, ["5", "amount"], " "))
      assert unlimited["config"] == %{"role" => "admin"}
      assert Enum.map(unlimited["outcomes"], & &1["key"]) == ["yes", "no"]

      assert [%{"second_person" => true, "label" => "Yes!"}, _, _] = ask.(steps_after(ctx, ["5", "choices", "0", "label"], " Yes! "))["outcomes"]
      refute is_map_key(hd(ask.(steps_after(ctx, ["5", "choices", "0", "second_person"], "false"))["outcomes"]), "second_person")
      assert Enum.at(ask.(steps_after(ctx, ["5", "choices", "1", "second_person"], "true"))["outcomes"], 2)["second_person"] == true
    end
  end

  describe "an address or a setting that may be a secret" do
    test "is in no value of the draft; an empty field keeps it, and what is typed replaces it" do
      {draft, opened} = Draft.open(everything())
      refute inspect(draft) =~ "s3cret"
      refute inspect(draft) =~ "%{\"a\" => 1}"
      assert ActionForm.kept(@webhook) == ["retries", {:host, "hooks.example.com"}]
      assert ActionForm.kept(%{"kind" => "gone_kind", "level" => "s3cret"}) == ["level"]
      assert ActionForm.kept(%{"kind" => "add_tag", "tag" => "late"}) == []

      url = fn draft -> hd(hd(Draft.built(draft, opened)["steps"])["config"]["actions"])["url"] end
      assert url.(draft) == @webhook["url"]
      assert url.(edit(draft, ["steps", "0", "actions", "0", "url"], " https://new.example.com ")) == "https://new.example.com"
    end

    test "of a kind of the app is changed line by line, and the lines that are not typed stay" do
      {draft, opened} = Draft.open(listed([%{"kind" => "page_someone", "level" => "high", "token" => 5}]))
      [step] = draft |> edit(["steps", "0", "actions", "0", "settings"], "level=low") |> Draft.attrs(opened) |> Map.fetch!(:steps)
      assert step["config"]["actions"] == [%{"kind" => "page_someone", "level" => "low", "token" => 5}]
    end

    test "is not given to an action of another kind, or to one that is new" do
      {draft, opened} = Draft.open(everything())
      email = draft |> edit(["steps", "0", "actions", "0"], %{"ref" => "s1/0", "kind" => "send_email", "template_key" => "t"}) |> Draft.built(opened)
      assert hd(hd(email["steps"])["config"]["actions"]) == %{"kind" => "send_email", "to" => "owner", "template_key" => "t"}

      for ref <- ["", "s1/9", "s1/-1", "s1/x", "nowhere/0", "w/0", "s1"] do
        draft = edit(draft, ["steps", "0", "actions", "0", "ref"], ref)
        refute is_map_key(hd(hd(Draft.built(draft, opened)["steps"])["config"]["actions"]), "url")
        assert [refusal] = at(problems(draft, opened), "s1")
        assert refusal =~ "Action 1 (Webhook): write the whole address"
      end
    end
  end

  describe "a posted form" do
    setup do
      {draft, opened} = Draft.open(everything())
      {:ok, draft: draft, opened: opened}
    end

    test "with an action of another kind keeps what was typed for a setting both have, and no default of the kind before" do
      {draft, _} = Draft.open(listed([%{"kind" => "notify"}]))
      row = fn draft -> hd(hd(draft["steps"])["actions"]) end
      kind = ["steps", "0", "actions", "0", "kind"]
      assert %{"kind" => "send_email", "template_key" => "", "to" => "owner"} = draft |> edit(kind, "send_email") |> row.()
      assert %{"template_key" => "mine"} = draft |> edit(["steps", "0", "actions", "0", "template_key"], "mine") |> edit(kind, "send_email") |> row.()
    end

    test "gives texts of known fields only", %{draft: draft} do
      odd = posted(draft) |> Map.merge(%{"name" => %{"x" => 1}, "status" => "active", "owner_id" => "me", "event" => <<255>>}) |> put_in(["steps", "0", "to"], "x") |> put_in(["steps", "x"], %{"key" => "forged"})
      assert Draft.from_params(draft, odd) == draft
      assert Draft.from_params(draft, "no form") == draft
      assert Draft.from_params(draft, %{"steps" => %{"_" => ""}, "conditions" => %{"_" => ""}}) == %{draft | "steps" => [], "conditions" => []}
    end

    test "keeps what a step does not show, and a list that it shows empty is empty", %{draft: draft} do
      shown = posted(draft) |> put_in(["steps", "0"], %{"key" => "s1", "ref" => "s1", "kind" => "actions", "title" => "t"})
      assert Draft.step(Draft.from_params(draft, shown), "s1") == %{Draft.step(draft, "s1") | "title" => "t"}
      emptied = put_in(shown, ["steps", "0", "actions"], %{"_" => ""})
      assert Draft.step(Draft.from_params(draft, emptied), "s1")["actions"] == []
    end

    test "with a field that is not available any more leaves that field as it is stored", %{draft: draft, opened: opened} do
      path = ["steps", "1", "conditions", "0", "attribute"]
      assert draft |> edit(path, Draft.unavailable()) |> Draft.attrs(opened) == %{}
      assert draft |> edit(["steps", "3", "attribute"], Draft.unavailable()) |> Draft.attrs(opened) == %{}
      assert %{steps: _} = draft |> edit(path, "id") |> Draft.attrs(opened)
    end

    test "never has two steps of one key or a step without", %{draft: draft} do
      for key <- ["", "s1"], do: assert(["s1", "s2", "w1" | _] = draft |> edit(["steps", "1", "key"], key) |> keys())
    end
  end

  describe "a new workflow" do
    test "is built of every kind of step, and a save writes all of it" do
      {draft, opened} = Draft.open(nil)
      draft = Draft.from_params(draft, posted(draft) |> Map.merge(%{"name" => "New", "trigger_kind" => "manual", "resource_key" => @person}))
      {:ok, draft, "s2"} = Draft.add_step(draft, "s1", "ok")
      draft = draft |> edit(["steps", "1", "kind"], "condition") |> edit(["steps", "1", "conditions", "0"], %{"attribute" => "company_id", "op" => "not_nil"})
      {:ok, draft, "s3"} = Draft.add_step(draft, "s2", "true")
      draft = draft |> edit(["steps", "2", "kind"], "person") |> edit(["steps", "2", "amount"], "2") |> edit(["steps", "2", "unit"], "days")
      {:ok, draft, "s4"} = Draft.add_step(draft, "s3", "yes")
      draft = draft |> edit(["steps", "3", "kind"], "wait") |> edit(["steps", "3", "amount"], "3")
      {:ok, draft, "s5"} = Draft.add_step(draft, "s3", "timeout")
      draft = done(Draft.add_row(draft, "s5", "actions"))

      assert Problems.of(draft, opened) == []
      assert %{name: "New", trigger_kind: "manual", resource_key: @person, event: nil, schedule_cron: nil, conditions: [], steps: steps} = Draft.attrs(draft, opened)

      assert steps == [
               actions("s1", [], "s2"),
               step("s2", "condition", %{"conditions" => [%{"attribute" => "company_id", "op" => "not_nil", "values" => []}]}, [out("true", "s3"), out("false", "end")]),
               step("s3", "person", %{"role" => "admin", "timeout_minutes" => 2880}, [out("yes", "s4", %{"label" => "Yes"}), out("no", "end", %{"label" => "No"}), out("timeout", "s5")]),
               actions("s5", [%{"kind" => "notify", "recipient" => "owner", "channel" => "in_app", "event_type" => "workflow.fired", "template_key" => "workflow_notify"}]),
               step("s4", "wait", %{"mode" => "for", "minutes" => 180}, [out("done", "end")])
             ]
    end
  end

  describe "the steps" do
    setup do
      {draft, opened} = Draft.open(stepped([actions("a", [], "b"), step("b", "wait", %{"mode" => "for", "minutes" => 5}, [out("done", "c")]), actions("c", [])]))
      {:ok, draft: draft, opened: opened}
    end

    test "a new one goes in on the way out it is asked for, and on to where that led", %{draft: draft} do
      {:ok, on_done, key} = Draft.add_step(draft, "b", "done")
      assert keys(on_done) == ["a", "b", key, "c"]
      assert goes(on_done, "b") == %{"done" => key}
      assert goes(on_done, key) == %{"ok" => "c", "failed" => "end_failed"}

      {:ok, on_failed, key} = Draft.add_step(draft, "a", "failed")
      assert goes(on_failed, "a") == %{"ok" => "b", "failed" => key}
      for {after_key, outcome} <- [{"x", "ok"}, {"a", "done"}], do: assert(Draft.add_step(draft, after_key, outcome) == {:error, :unknown_step})
    end

    test "a removed one leaves its place to where it went on; the last one stays", %{draft: draft, opened: opened} do
      without_b = done(Draft.remove_step(draft, "b"))
      assert keys(without_b) == ["a", "c"]
      assert goes(without_b, "a")["ok"] == "c"
      assert problems(without_b, opened) == []

      assert keys(done(Draft.remove_step(draft, "a"))) == ["b", "c"]
      only = without_b |> Draft.remove_step("c") |> done()
      assert goes(only, "a")["ok"] == "end"
      assert Draft.remove_step(only, "a") == {:error, :last_step}
      assert Draft.remove_step(draft, "x") == {:error, :unknown_step}
    end

    test "one with two ways on leaves what led to it open, for the author to say, and the step says so", %{draft: draft, opened: opened} do
      asked = edit(draft, ["steps", "1", "kind"], "person")
      assert %{"yes" => "c", "no" => "end"} = goes(asked, "b")
      without = done(Draft.remove_step(asked, "b"))
      assert goes(without, "a")["ok"] == ""
      assert at(problems(without, opened), "a") == ["Say where the workflow goes after this step."]
      assert without |> edit(["steps", "0", "to", "ok"], "c") |> problems(opened) == []
    end

    test "the first one removed, a run begins where that one went on", %{opened: opened} do
      {draft, _} = Draft.open(stepped([actions("a", [], "c"), actions("b", []), actions("c", [], "b")]))
      without = done(Draft.remove_step(draft, "a"))
      assert keys(without) == ["c", "b"]
      assert problems(without, opened) == []
    end

    test "one that leads to itself is removed without a trace", %{draft: draft} do
      around = edit(draft, ["steps", "1", "to", "done"], "b")
      assert goes(done(Draft.remove_step(around, "b")), "a")["ok"] == "end"
    end

    test "move by one place, not over the edge, and lead where they led", %{draft: draft} do
      assert keys(done(Draft.move_step(draft, "c", "up"))) == ["a", "c", "b"]
      assert keys(done(Draft.move_step(draft, "a", "down"))) == ["b", "a", "c"]
      for key <- ["a", "b", "c"], do: assert(goes(done(Draft.move_step(draft, "c", "up")), key) == goes(draft, key))
      for {key, way} <- [{"a", "up"}, {"c", "down"}], do: assert(Draft.move_step(draft, key, way) == {:error, :at_the_edge})
      assert Draft.move_step(draft, "x", "up") == {:error, :unknown_step}
    end

    test "of another kind goes on where it did", %{draft: draft} do
      for {kind, ways} <- [
            {"condition", %{"true" => "c", "false" => "end"}},
            {"person", %{"yes" => "c", "no" => "end"}},
            {"actions", %{"ok" => "c", "failed" => "end_failed"}}
          ],
          do: assert(draft |> edit(["steps", "1", "kind"], kind) |> goes("b") == ways)

      assert draft |> edit(["steps", "0", "kind"], "wait") |> goes("a") == %{"done" => "b"}
      assert draft |> edit(["steps", "1", "mode"], "event") |> goes("b") == %{"done" => "c", "timeout" => "end"}
    end

    test "rows are added and removed in each list, and in no other", %{draft: draft} do
      draft = draft |> Draft.add_row(nil, "conditions") |> done() |> Draft.add_row("a", "actions") |> done() |> Draft.add_row("a", "actions") |> done()
      assert length(draft["conditions"]) == 1 and length(Draft.step(draft, "a")["actions"]) == 2
      assert length(Draft.step(done(Draft.remove_row(draft, "a", "actions", 0)), "a")["actions"]) == 1
      for index <- [5, -1], do: assert(Draft.remove_row(draft, "a", "actions", index) == {:ok, draft})
      assert done(Draft.remove_row(draft, nil, "conditions", 0))["conditions"] == []

      for {key, list} <- [{nil, "steps"}, {"a", "to"}, {"x", "actions"}], do: assert(Draft.add_row(draft, key, list) == {:error, :unknown_step})

      asked = draft |> edit(["steps", "1", "kind"], "person") |> Draft.add_row("b", "choices") |> done() |> Draft.add_row("b", "choices") |> done()
      assert ["yes", "no", "choice_1", "choice_2"] = Enum.map(Draft.step(asked, "b")["choices"], & &1["key"])
    end
  end

  describe "a problem" do
    defp worded(steps, attrs \\ %{resource_key: @person}) do
      {draft, opened} = Draft.open(stepped(steps, attrs))
      problems(draft, opened)
    end

    test "is at the step it belongs to, all of them at once, in words and without the value" do
      steps = [
        step("a", "wait", %{"mode" => "for", "minutes" => 0}, [out("done", "b")]),
        actions("b", [], "c"),
        step("c", "person", %{"role" => "admin", "timeout_minutes" => 999_999_999}, [out("yes", "end"), out("timeout", "end")])
      ]

      assert worded(steps) == [%{step: "a", message: "Say how long, as a whole number greater than 0."}, %{step: "c", message: "A wait or a time limit is at most 365 days."}]
    end

    test "of one step does not hide that of another, whatever kind it is" do
      steps = [actions("a", [%{"kind" => "webhook"}], "b"), step("b", "wait", %{"mode" => "for", "minutes" => 0}, [out("done", "end")]), actions("c", [%{"kind" => "add_tag"}])]
      assert ["a", "b", "c"] = Enum.map(worded(steps), & &1.step)
      assert [%{step: "a"}, %{step: "c", message: "No other step leads here" <> _}] = worded(List.replace_at(steps, 1, actions("b", [])) |> List.replace_at(2, actions("c", [])))
    end

    test "names the action it is about" do
      assert [%{step: "a", message: message}] = worded([actions("a", [%{"kind" => "notify"}, %{"kind" => "webhook", "url" => "ftp://s3cret"}])])
      assert message == "Action 2 (Webhook): write the whole address, beginning with https://."
      assert [%{message: "Action 1: this app does not have this kind" <> _}] = worded([actions("a", [%{"kind" => "s3cret_kind"}])])
    end

    test "of a field a workflow cannot use does not name the field" do
      condition = fn attribute -> [step("a", "condition", %{"conditions" => [%{"attribute" => attribute, "op" => "not_nil", "values" => []}]}, [out("true", "end"), out("false", "end")])] end
      assert [%{step: "a", message: message}] = worded(condition.("full_name"))
      assert message =~ "a field that a workflow cannot use"
      refute message =~ "full_name"
      assert worded(condition.("company_id")) == []
      assert [%{step: nil, message: "A condition of the workflow uses a field" <> _}] = worded([actions("a", [])], %{resource_key: @person, conditions: [%{"attribute" => "emails", "op" => "not_nil"}]})
    end

    test "of the workflow itself comes first" do
      {draft, opened} = Draft.open(nil)
      assert [%{step: nil, message: "Give the workflow a name."}, %{step: nil, message: "Say which records start the workflow."}] = problems(draft, opened)
      named = draft |> edit(["name"], "x") |> edit(["resource_key"], "Not.A.Module")
      assert [%{step: nil, message: "The kind of record is not one this app has."}] = problems(named, opened)
    end

    test "every reason a save can refuse steps for has a sentence of its own" do
      source = File.read!(Path.expand("../../../../samen_core/lib/samen/automation/steps/validate.ex", __DIR__))
      said_elsewhere = ~w(action_refused field_not_eligible invalid_config not_authorized)
      # The form cannot make these: they are refused as "cannot be saved as it is".
      not_from_the_form = ~w(invalid_steps invalid_step invalid_key unknown_kind unknown_field invalid_actions duplicate_outcome duplicate_key wrong_outcomes steps error ok)
      reasons = ~r/(?:-> |do: |refuse\():([a-z_]+)/ |> Regex.scan(source, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
      # Its sentences are the atoms this test looks up.
      Code.ensure_loaded!(Problems)
      assert "unreachable" in reasons and "too_many_steps" in reasons

      for reason <- reasons -- (said_elsewhere ++ not_from_the_form),
          do: refute(Problems.message(String.to_existing_atom(reason)) =~ "cannot be saved as it is", reason)
    end
  end

  test "what somebody else changed is named by field and by step" do
    steps = [actions("a", [], "b"), actions("b", [])]
    {_, before} = Draft.open(stepped(steps))
    assert Draft.differences(before, before) == []
    [a, b] = steps
    c = actions("c", [])
    {_, now} = Draft.open(stepped([b, %{a | "title" => "x"}, c], %{name: "other", conditions: [%{"attribute" => "id"}]}))
    assert Draft.differences(before, now) == ["name", "conditions", {:step, :added, c}, {:step, :changed, %{a | "title" => "x"}}, :order]
    {_, less} = Draft.open(stepped([%{b | "title" => nil}]))
    assert Draft.differences(before, less) == [{:step, :removed, a}]
  end
end
