defmodule Samen.WebTest.AutomationRuns do
  @moduledoc "Workflows, their runs and the wiring of the engine for the tests of the run pages."

  require Ash.Query

  alias Samen.Automation.{Definition, Engine}
  alias Samen.WebTest.Automation.{Run, Transition, Workflow}
  alias Samen.WebTest.Crm.Person

  @doc "Wire the engine to the test host's workflow resources until the test ends."
  def wire! do
    before = Application.get_env(:samen_core, Samen.Automation)
    Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, run_module: Run, transition_module: Transition, repo: Samen.WebTest.Repo)
    ExUnit.Callbacks.on_exit(fn -> if before, do: Application.put_env(:samen_core, Samen.Automation, before), else: Application.delete_env(:samen_core, Samen.Automation) end)
  end

  @doc "An active workflow that is started by hand; `attrs` override."
  def workflow!(org_id, owner_id, steps, attrs \\ %{}) do
    %{org_id: org_id, owner_id: owner_id, name: "Approve the offer", status: :active, trigger_kind: :manual, steps: steps}
    |> Map.merge(attrs)
    |> then(&Ash.Changeset.for_create(Workflow, :create, &1, authorize?: false))
    |> Ash.create!()
    |> Map.put(:org_id, org_id)
  end

  @doc "Start `workflow`, on `record` when given, and run it as far as it goes; the run."
  def start!(workflow, record \\ nil) do
    id = if record, do: record.id, else: "manual"
    subject = if record, do: "samen:person:#{id}", else: "samen:workflow:#{workflow.id}:manual"

    args =
      Definition.put_pin(
        %{"org_id" => workflow.org_id, "workflow_id" => workflow.id, "event_id" => Ash.UUID.generate(), "trigger_kind" => "manual", "subject_ref" => subject, "record_id" => record && id},
        workflow
      )

    before = Enum.map(runs(workflow), & &1.id)
    :ok = Engine.start(args, %Oban.Job{attempt: 1, max_attempts: 3})
    drain()
    # by id: two runs can begin in the same instant
    [run] = Enum.reject(runs(workflow), &(&1.id in before))
    run
  end

  defp runs(workflow), do: Run |> Ash.Query.filter(workflow_id == ^workflow.id) |> Ash.read!(authorize?: false)

  @doc "Run the jobs of the engine until there are none."
  def drain, do: for(queue <- [:automation, :automation_steps, :automation_emails], do: Oban.drain_queue(queue: queue, with_recursion: true))

  @doc "The run as it is stored now."
  def now(run), do: Ash.get!(Run, run.id, authorize?: false)

  @doc "A step that asks for a decision."
  def ask(config, outcomes, title \\ "Is the price right?"), do: %{"key" => "ask", "kind" => "person", "title" => title, "config" => config, "outcomes" => outcomes}

  @doc "One outcome of a step."
  def out(key, to, more \\ %{}), do: Map.merge(%{"key" => key, "label" => nil, "to" => to}, more)

  @doc "What a browser posts for the form of `page`: every named field with the value it shows, as the server decodes it."
  def form(page) do
    ~r{<input([^>]*)>|<select([^>]*)>(.*?)</select>|<textarea([^>]*)>(.*?)</textarea>}s
    |> Regex.scan(page)
    |> Enum.flat_map(fn
      [_, input] -> if attribute(input, "type") == "checkbox" and not (input =~ ~r/ checked/), do: [], else: [{attribute(input, "name"), attribute(input, "value") || ""}]
      [_, "", select, options] -> [{attribute(select, "name"), chosen(options)}]
      [_, "", "", "", area, text] -> [{attribute(area, "name"), text |> String.replace_prefix("\n", "") |> plain()}]
    end)
    |> Enum.reject(fn {name, _value} -> name == nil end)
    |> URI.encode_query()
    |> Plug.Conn.Query.decode()
    |> Map.take(["w"])
  end

  defp attribute(tag, name), do: with([_, value] <- Regex.run(~r/ #{name}="([^"]*)"/, tag), do: plain(value))
  defp plain(text), do: Enum.reduce([{"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&#39;", "'"}, {"&amp;", "&"}], text, fn {from, to}, text -> String.replace(text, from, to) end)

  defp chosen(options) do
    tags = for [tag] <- Regex.scan(~r/<option[^>]*>/, options), do: tag
    attribute(Enum.find(tags, hd(tags), &(&1 =~ ~r/ selected/)), "value") || ""
  end

  @doc "A person record of the organisation, with a protected name."
  def person!(org_id) do
    Person
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org_id, full_name: %Samen.Type.FullName{first: "Quillon", last: "Recordname"}, emails: [%{label: "work", address: "quillon@example.test"}]},
      authorize?: false
    )
    |> Ash.create!()
  end
end
