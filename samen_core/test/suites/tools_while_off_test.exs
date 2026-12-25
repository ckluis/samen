defmodule Samen.Suites.ToolsWhileOffTest.Note do
  @moduledoc false
  use Ash.Resource, domain: Samen.Suites.ToolsWhileOffTest.Notes, data_layer: Ash.DataLayer.Ets, authorizers: [Ash.Policy.Authorizer], extensions: [AshJsonApi.Resource]

  json_api do
    type("off_note")
    show_fields([:id])
    derive_filter?(false)

    routes do
      base("/off_notes")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy always() do
      authorize_if(always())
    end
  end
end

defmodule Samen.Suites.ToolsWhileOffTest.Notes do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Samen.Suites.ToolsWhileOffTest.Note)
  end

  def __samen_suite_id__, do: :docs
end

defmodule Samen.Suites.ToolsWhileOffTest do
  @moduledoc """
  What a workflow, an agent, an MCP client and a model are offered while a suite is off (`Samen.Suites`, ADR-059 §4): nothing of it. A step or a
  call that names such an action all the same is refused, and nothing of it runs.
  """
  use ExUnit.Case, async: false

  import SamenCore.Support.SuiteSwitch

  alias Samen.AI.Agent.Tools
  alias Samen.AI.{Catalog, Mcp, ToolSurface}
  alias Samen.Automation.{Action, Compile, Context}
  alias SamenCore.Support.SuiteFixture

  defmodule Invoice do
    @moduledoc "An action of an app about its invoices, which an agent can use too."
    @behaviour Action

    @impl true
    def kind, do: :invoice_tool
    @impl true
    def suite, do: :billing
    @impl true
    def validate(config, _resource_key), do: {:ok, config}
    @impl true
    def run(_config, _ctx) do
      send(self(), :ran)
      {:ok, %{kind: :invoice_tool}}
    end
    @impl true
    def undo(_config, _meta, _ctx) do
      send(self(), :undone)
      :ok
    end
    @impl true
    def tool_schema, do: %{name: "invoice_tool", description: "Reads one invoice.", params: []}
    @impl true
    def effect, do: :read
  end

  defmodule Fails do
    @moduledoc "An action of no suite that fails, so that the one before it is undone."
    @behaviour Action

    @impl true
    def kind, do: :fails
    @impl true
    def validate(config, _resource_key), do: {:ok, config}
    @impl true
    def run(_config, _ctx) do
      Application.put_env(:samen_core, Samen.Suites, off: [:billing])
      {:error, :write_failed}
    end
  end

  setup do
    before = Application.fetch_env(:samen_core, Action)
    Application.put_env(:samen_core, Action, extra: %{"invoice_tool" => Invoice, "fails" => Fails})

    on_exit(fn ->
      with {:ok, value} <- before, do: Application.put_env(:samen_core, Action, value), else: (:error -> Application.delete_env(:samen_core, Action))
      Tools.refresh()
    end)
  end

  defp fire(kinds), do: Compile.run(Enum.map(kinds, &%{"kind" => &1}), %Context{org_id: "o", workflow_id: "w", subject_ref: "samen:x:1"})

  test "every action of the framework names its suite, or that it is of none" do
    assert for({kind, module} <- Map.drop(Action.registry(), ["invoice_tool", "fails"]), Action.suite_of(module) not in [:kernel | Samen.Suites.ids()], do: kind) == []
    assert Action.suite_of(Samen.Automation.Actions.EnqueueReminder) == :automation
    assert Action.suite_of(Fails) == nil
  end

  test "a step is not offered an action of a suite that is off, and one that has it fails without running it; CONTROL: on, it runs" do
    assert "invoice_tool" in Action.offered_kinds()
    assert {:ok, [%{status: :succeeded}]} = fire(["invoice_tool"])
    assert_received :ran

    off!([:billing])
    refute "invoice_tool" in Action.offered_kinds()
    assert "fails" in Action.offered_kinds()
    assert {:error, %{error_kind: :suite_off}} = failed(fire(["invoice_tool"]))
    refute_received :ran
    # the workflow that has it can still be read and saved
    assert Action.module_for("invoice_tool") == Invoice
  end

  test "an action that was done before its suite went off is undone when a later one fails" do
    on_exit(&on!/0)
    assert {:error, %{error_kind: :write_failed}} = failed(fire(["invoice_tool", "fails"]))
    assert_received :undone
  end

  defp failed({:error, %{errors: errors}}), do: {:error, Enum.find_value(errors, &(&1.error[:status] == :failed && &1.error))}

  test "an agent goes on without the tool, and a model that names it is refused; CONTROL: on, it has it" do
    agent = %{tools: ["fetch_record", "invoice_tool"]}
    kinds = fn -> with {:ok, tools} <- Tools.resolve_definition(agent, :tenant), do: Enum.map(tools, & &1.kind) end
    assert kinds.() == ["fetch_record", "invoice_tool"]

    off!([:billing])
    assert kinds.() == ["fetch_record"]
    assert ToolSurface.resolve(:tenant, "invoice_tool") == {:error, {:unknown_tool, "invoice_tool"}}
    {:ok, tools} = Tools.resolve_definition(agent, :tenant)
    assert Tools.resolve_call(tools, "invoice_tool") == {:error, :tool_refused}
    # a tool that does not exist is still a mistake of the definition
    assert Tools.resolve_definition(%{tools: ["no_such_tool"]}, :tenant) == {:error, :invalid_tools}
  end

  test "the catalogue a model gets has no table of the suite; the dictionary of the app has it" do
    SuiteFixture.stand_for!(:cms)
    names = fn dict -> Enum.map(dict["tables"], & &1["table_name"]) end
    whole = Catalog.dict([SuiteFixture.Article])
    assert "emb_article" in names.(Catalog.schema())

    off!([:cms])
    mine = Samen.Catalog.resource_modules(Samen.Suites.on_domains())
    refute SuiteFixture.Article in mine
    assert names.(Catalog.schema()) == names.(Catalog.dict(mine))
    assert Catalog.dict([SuiteFixture.Article]) == whole
    assert SuiteFixture.Article in Samen.Catalog.resource_modules(Samen.HostDomains.registry())
  end

  test "the names of the MCP tools are those of the suites that are on" do
    before = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
    Application.put_env(:samen_core, :host_domains, [__MODULE__.Notes])
    assert Mcp.tool_names() == ["off_note_index"]
    assert ToolSurface.surfaces_of("off_note_index") == [:mcp]
    assert Mix.Tasks.Samen.Verify.ToolSurface.violations() == []

    off!([:docs])
    assert Mcp.tool_names() == []
    assert ToolSurface.resolve(:mcp, "off_note_index") == {:error, {:unknown_tool, "off_note_index"}}
    assert Mix.Tasks.Samen.Verify.ToolSurface.violations() == []
  end
end
