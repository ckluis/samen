defmodule Demo.McpCallGateTest do
  @moduledoc """
  A generated MCP tool call is gated by the same source as the list, on every path, before anything else: the allowed
  set of `Samen.Api.Help.allowed/2` answers first, so an unknown name, a hidden tool, a hidden tool with a bad argument
  and a hidden tool with a bad cursor are one answer, byte for byte, with the same work done. Every refusal here is
  paired with a control: the same call from a caller who may use the tool behaves normally.
  """
  use Demo.ApiCase, async: false

  alias Samen.AI.Mcp.{Call, Tools}

  @router DemoWeb.Api.Router
  @route Demo.McpRoute.Router
  @fixtures [Demo.McpRoute.Untyped, Demo.McpRoute.Part, Demo.McpRoute.Raised, Demo.McpRoute.Hub, Demo.McpRoute.Dated]

  setup do
    Enum.each(@fixtures, &Ash.DataLayer.Ets.stop/1)
    :ok
  end

  defp actor(raw), do: api_get("/orgs", raw).private.samen_api_actor
  defp bytes(result), do: :erlang.term_to_binary(result)

  defp key(scopes) do
    org = mk_org("Gate#{System.unique_integer([:positive])}")
    {raw, _} = mk_api_key(org.id, scopes: scopes)
    {org, actor(raw)}
  end

  defp names(actor, router) do
    {:ok, tools} = Tools.list(actor, router)
    Enum.map(tools, & &1["name"])
  end

  defp seed(resource, attrs), do: Ash.Seed.seed!(resource, attrs)

  describe "the help gate comes first" do
    test "RED: a hidden list tool with a bad cursor answers as an unknown name; CONTROL: an allowed caller gets invalid_argument" do
      org = mk_org("GateCursor")
      mk_contact(org.id, %{display_name: "Visible"})
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      a = actor(raw)

      refute "user_index" in names(a, @router)
      unknown = Call.run(a, @router, "no_such_tool", %{"after" => "x"})
      assert {:error, %{"code" => "forbidden"}} = unknown

      assert bytes(Call.run(a, @router, "user_index", %{"after" => "x"})) == bytes(unknown)
      assert bytes(Call.run(a, @router, "user_index", %{"after" => "x", "limit" => 2})) == bytes(unknown)

      assert "contact_index" in names(a, @router)
      assert {:error, %{"code" => "invalid_argument"}} = Call.run(a, @router, "contact_index", %{"after" => "x"})
      assert {:ok, %{"data" => [%{"display_name" => "Visible"}]}} = Call.run(a, @router, "contact_index", %{})
    end

    test "RED: a hidden tool with a malformed date or decimal answers as an unknown name; CONTROL: an allowed caller gets invalid_argument" do
      seed(Demo.McpRoute.Dated, %{name: "dated row"})
      {_org, hidden} = key(%{"mcprt.counting" => ["read"]})
      {_org, open} = key(%{"all" => ["read"]})

      refute "dated_index" in names(hidden, @route)
      unknown = Call.run(hidden, @route, "no_such_tool", %{"on" => "not-a-date"})

      for args <- [%{"on" => "not-a-date"}, %{"amount" => "12x"}, %{"on" => "2026-13-45", "amount" => "1.5"}] do
        assert bytes(Call.run(hidden, @route, "dated_index", args)) == bytes(unknown)
        assert {:error, %{"code" => "invalid_argument"}} = Call.run(open, @route, "dated_index", args)
      end

      assert {:ok, %{"data" => [%{"name" => "dated row"}]}} =
               Call.run(open, @route, "dated_index", %{"on" => "2026-11-28", "amount" => "1.5"})
    end

    test "RED: unknown, hidden and hidden-with-bad-input calls run the same survey; CONTROL: the survey does count" do
      {_org, a} = key(%{"mcprt.counting" => ["read"]})
      refute "hub_index" in names(a, @route)

      count = fn name, args ->
        Demo.HelpFixture.Counted.reset()
        result = Call.run(a, @route, name, args)
        {Demo.HelpFixture.Counted.count(), result}
      end

      {unknown_count, unknown} = count.("no_such_tool", %{})
      assert unknown_count > 0, "the survey of help did not run for an unknown name"

      for {name, args} <- [{"hub_index", %{}}, {"hub_index", %{"after" => "x"}}, {"hub_index", %{"bogus" => 1}}, {"hub_get", %{}}] do
        {n, result} = count.(name, args)
        assert n == unknown_count, "#{name} #{inspect(args)}: survey ran #{n} times, an unknown name #{unknown_count}"
        assert bytes(result) == bytes(unknown)
      end
    end

    test "run/5 reads no option that skips the gate or the authorization" do
      {_org, a} = key(%{"mcprt.counting" => ["read"]})
      plain = Call.run(a, @route, "hub_index", %{})

      assert {:error, %{"code" => "forbidden"}} = plain
      assert bytes(Call.run(a, @route, "hub_index", %{}, help_gate: false, authorize?: false, skip_help: true)) == bytes(plain)
    end
  end

  describe "a route help cannot list is not a tool" do
    setup do
      {org, a} = key(%{"all" => ["read"]})
      hub = seed(Demo.McpRoute.Hub, %{name: "the hub"})
      seed(Demo.McpRoute.Part, %{name: "a part", hub_id: hub.id})
      seed(Demo.McpRoute.Untyped, %{name: "untyped-canary-4f3e", hub_id: hub.id})
      seed(Demo.McpRoute.Raised, %{name: "raised-canary-9k2d", hub_id: hub.id})
      %{org: org, actor: a, hub: hub}
    end

    test "RED: a related route to an untyped destination is not a tool and returns no row; CONTROL: a typed destination works", ctx do
      %{actor: a, hub: hub} = ctx
      untyped = ["hub_get_related_untyped_things", "hub_relationship_untyped_things"]

      # the destination's own read policy allows this actor: the rows are there to be returned
      assert [%{name: "untyped-canary-4f3e"}] = Ash.read!(Demo.McpRoute.Untyped, actor: a)

      {:ok, vocabulary} = Tools.vocabulary(@route)
      listed = names(a, @route)
      {:ok, omitted} = Tools.omitted(@route)

      for name <- untyped do
        refute name in Enum.map(vocabulary, & &1.name)
        refute name in listed
        assert %{reason: :destination} = Enum.find(omitted, &(&1.name == name))
        assert {:error, %{"code" => "forbidden"} = refused} = Call.run(a, @route, name, %{"id" => hub.id})
        assert bytes({:error, refused}) == bytes(Call.run(a, @route, "no_such_tool", %{"id" => hub.id}))
        assert Call.run_ash_alone_for_test(a, @route, name, %{"id" => hub.id}) == {:error, refused}
        refute inspect(refused) =~ "untyped-canary"
      end

      assert "hub_get_related_parts" in listed
      assert {:ok, %{"data" => [%{"name" => "a part"}]}} = Call.run(a, @route, "hub_get_related_parts", %{"id" => hub.id})
      assert {:ok, %{"data" => [%{"id" => _}]}} = Call.run(a, @route, "hub_relationship_parts", %{"id" => hub.id})
    end

    test "RED: a route help hides because a policy check errors is not callable; CONTROL: a plain destination is", ctx do
      %{actor: a, hub: hub} = ctx
      name = "hub_get_related_raised_things"

      assert {:ok, %{name: ^name}} = Tools.lookup(@route, name)
      refute name in names(a, @route)

      assert {:error, %{"code" => "forbidden"} = refused} = Call.run(a, @route, name, %{"id" => hub.id})
      refute inspect(refused) =~ "raised-canary"

      # under Ash alone the read does not return the row either: it errors, and help says the same
      assert {:error, %{"code" => alone}} = Call.run_ash_alone_for_test(a, @route, name, %{"id" => hub.id})
      assert alone in ["service_unavailable", "forbidden"]

      assert {:ok, %{"data" => [_]}} = Call.run(a, @route, "hub_get_related_parts", %{"id" => hub.id})
    end
  end

  describe "the read without the help gate" do
    test "RED: with the flag off it answers the fixed refusal and reads nothing; CONTROL: with it on the same call reads the row" do
      {_org, a} = key(%{"all" => ["read"]})
      hub = seed(Demo.McpRoute.Hub, %{name: "the hub"})
      args = %{"id" => hub.id}

      assert {:ok, %{"data" => %{"name" => "the hub"}}} = Call.run_ash_alone_for_test(a, @route, "hub_get", args)

      previous = Application.fetch_env!(:samen_core, :mcp_ash_alone_for_test)
      Application.put_env(:samen_core, :mcp_ash_alone_for_test, false)
      on_exit(fn -> Application.put_env(:samen_core, :mcp_ash_alone_for_test, previous) end)

      assert {:error, %{"code" => "forbidden"} = refused} = Call.run_ash_alone_for_test(a, @route, "hub_get", args)
      assert bytes({:error, refused}) == bytes(Call.run(a, @route, "no_such_tool", args))
      refute inspect(refused) =~ "the hub"
    end
  end

  describe "the vocabulary holds only what help can list" do
    test "RED: the read under Ash alone agrees with help for every routed type help can describe; CONTROL: it did read rows" do
      hub = seed(Demo.McpRoute.Hub, %{name: "the hub"})
      seed(Demo.McpRoute.Part, %{name: "a part", hub_id: hub.id})
      seed(Demo.McpRoute.Raised, %{name: "raised row", hub_id: hub.id})
      seed(Demo.McpRoute.Dated, %{name: "dated row"})

      types = ~w(hub part raised counting dated)
      {:ok, vocabulary} = Tools.vocabulary(@route)
      specs = Enum.filter(vocabulary, &(&1.type in types))
      assert length(specs) >= 9

      callers =
        for scopes <- [%{"all" => ["read"]}, %{"mcprt.counting" => ["read"]}, %{"mcprt" => ["read"]}, %{}] do
          elem(key(scopes), 1)
        end

      rows =
        for a <- callers, spec <- specs do
          args = if spec.route.type in [:get, :get_related, :relationship], do: %{"id" => hub.id}, else: %{}
          ash = Call.run_ash_alone_for_test(a, @route, spec.name, args)
          {spec.name, spec.name in names(a, @route), ash}
        end

      for {name, listed?, ash} <- rows do
        assert listed? == match?({:ok, _}, ash), "#{name}: help lists it #{listed?}, Ash alone answered #{inspect(ash)}"
      end

      assert Enum.any?(rows, fn {_, listed?, ash} -> listed? and match?({:ok, _}, ash) end)
      assert Enum.any?(rows, fn {_, listed?, ash} -> not listed? and not match?({:ok, _}, ash) end)
    end

    test "RED: no tool of the vocabulary is one help can never list; CONTROL: an all-scopes owner lists every tool but the two whose policy raises" do
      {_org, owner} = key(%{"all" => ["read"]})
      {:ok, vocabulary} = Tools.vocabulary(@route)
      listed = names(owner, @route)

      never = for spec <- vocabulary, spec.name not in listed, do: spec.name
      assert never == ["hub_get_related_raised_things", "raised_index"]

      for router <- [@router, Demo.ScopeFixture.Router, Demo.McpFixture.Router] do
        {:ok, tools} = Tools.vocabulary(router)
        {_org, all} = key(%{"all" => ["read"]})
        assert Enum.map(tools, & &1.name) -- names(all, router) == [], "#{inspect(router)}: a tool help never lists"
      end
    end
  end
end
