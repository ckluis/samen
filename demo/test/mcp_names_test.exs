defmodule Demo.McpNamesTest do
  @moduledoc """
  Which routes are tools and what they are called: a name that is not usable, an argument that collides with a property
  the tool adds itself, a colliding base name told apart by the action. Every route left out is named by
  `Samen.AI.Mcp.Tools.omitted/1` with its reason and reported once; the guard that the host leaves none out is in
  `Demo.McpToolsTest`.
  """
  use Demo.ApiCase, async: false

  alias Samen.AI.Mcp.Tools

  @route Demo.McpRoute.Router
  @long "this_type_is_far_too_long_to_make_a_tool_name_within_sixty_four_characters_index"

  defp fresh_router do
    name = Module.concat(__MODULE__, "FreshRouter#{System.unique_integer([:positive])}")

    Module.create(
      name,
      quote do
        @doc false
        def domains, do: [Demo.McpRoute.Domain]
      end,
      Macro.Env.location(__ENV__)
    )

    name
  end

  describe "a route that is not a tool" do
    test "RED: a name that is not [a-z0-9_]{1,64} is omitted with its reason and reported once; CONTROL: a well-formed name is a tool" do
      handler = "mcp-names-#{System.unique_integer([:positive])}"
      pid = self()
      :telemetry.attach(handler, [:samen, :core, :read, :error], fn _e, _m, meta, _c -> send(pid, {:reported, meta[:read]}) end, nil)
      on_exit(fn -> :telemetry.detach(handler) end)

      router = fresh_router()
      assert {:ok, omitted} = Tools.omitted(router)
      assert {:ok, _} = Tools.omitted(router)

      assert %{reason: :name} = Enum.find(omitted, &(&1.name == "line-item_index"))
      assert %{reason: :name} = Enum.find(omitted, &(&1.name == @long))

      assert_received {:reported, :mcp_tool_name}
      assert_received {:reported, :mcp_tool_name}
      refute_received {:reported, :mcp_tool_name}

      {:ok, vocabulary} = Tools.vocabulary(router)
      names = Enum.map(vocabulary, & &1.name)
      refute "line-item_index" in names
      refute @long in names
      assert "part_index" in names
    end

    test "RED: an argument named like a property the tool adds itself makes the tool unrepresentable; CONTROL: other arguments are published" do
      {:ok, vocabulary} = Tools.vocabulary(@route)
      refute "collide_index" in Enum.map(vocabulary, & &1.name)

      {:ok, omitted} = Tools.omitted(@route)
      assert %{reason: :argument_name} = Enum.find(omitted, &(&1.name == "collide_index"))

      assert {:ok, %{input: %{"properties" => props}}} = Tools.lookup(@route, "dated_index")
      assert Map.keys(props) |> Enum.sort() == ["after", "amount", "limit", "on", "tags"]
    end
  end

  describe "names that collide" do
    test "RED: two index routes of one resource are told apart by their action; CONTROL: a name that does not collide is left as it is" do
      {:ok, vocabulary} = Tools.vocabulary(@route)
      names = Enum.map(vocabulary, & &1.name)

      assert "twice_index_read" in names
      assert "twice_index_recent" in names
      refute "twice_index" in names
      assert "part_index" in names
      assert {:ok, %{action: %{name: :recent}}} = Tools.lookup(@route, "twice_index_recent")
    end
  end

  describe "everything left out is accounted for" do
    test "the fixture's omissions are exactly these, each with its reason" do
      assert {:ok, omitted} = Tools.omitted(@route)

      assert Enum.map(omitted, &{&1.name, &1.reason}) == [
               {"collide_index", :argument_name},
               {"context_tenant_index", :tenancy},
               {"hub_get_related_untyped_things", :destination},
               {"hub_relationship_untyped_things", :destination},
               {"limited_index", :page_shape},
               {"line-item_index", :name},
               {"opaque_index", :attribute_type},
               {"other_tenant_index", :tenancy},
               {@long, :name}
             ]
    end
  end
end
