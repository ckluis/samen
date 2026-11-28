defmodule Demo.McpPagingTest do
  @moduledoc """
  A generated MCP list pages through the action's own pagination when it has one (a required page, a largest page
  smaller than the default), exposes only `limit` and an opaque `after` that is the id, and serves an action that
  limits or offsets its own rows exactly as the JSON:API serves it or not at all, never more rows.
  """
  use Demo.ApiCase, async: false

  alias Samen.AI.Mcp.{Call, Tools}

  @route Demo.McpRoute.Router
  @resources [Demo.McpRoute.Paged, Demo.McpRoute.Capped, Demo.McpRoute.Limited, Demo.McpRoute.Sneaky]

  setup do
    Enum.each(@resources, &Ash.DataLayer.Ets.stop/1)
    org = mk_org("Paging#{System.unique_integer([:positive])}")
    {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
    %{actor: api_get("/orgs", raw).private.samen_api_actor}
  end

  defp seed(resource, n), do: for(i <- 1..n, do: Ash.Seed.seed!(resource, %{name: "row #{i}"}))

  defp page_through(actor, name, limit, cursor \\ nil, seen \\ []) do
    args = %{"limit" => limit} |> then(&if(cursor, do: Map.put(&1, "after", cursor), else: &1))
    {:ok, %{"data" => data, "page" => page}} = Call.run(actor, @route, name, args)
    assert length(data) <= limit
    seen = seen ++ Enum.map(data, & &1["id"])

    case page do
      %{"more" => true, "next" => next} -> page_through(actor, name, limit, next, seen)
      %{"more" => false, "next" => nil} -> seen
    end
  end

  describe "an action that paginates" do
    test "RED: a list read whose pagination is required is served, paged by id; CONTROL: Ash refuses the same read without a page", %{actor: a} do
      rows = seed(Demo.McpRoute.Paged, 5)

      assert {:error, _} = Ash.read(Demo.McpRoute.Paged, actor: a, authorize?: true, page: false)

      assert {:ok, %{"data" => first, "page" => %{"more" => true, "next" => next}}} =
               Call.run(a, @route, "paged_index", %{"limit" => 2})

      assert length(first) == 2
      assert next == List.last(first)["id"]
      assert Enum.sort(page_through(a, "paged_index", 2)) == Enum.sort(Enum.map(rows, & &1.id))
      assert {:ok, %{"data" => default}} = Call.run(a, @route, "paged_index", %{})
      assert length(default) == 3
    end

    test "RED: a largest page smaller than the default limit bounds the tool, and a page is never longer than it; CONTROL: paging visits every row once", %{actor: a} do
      rows = seed(Demo.McpRoute.Capped, 5)
      {:ok, %{input: input}} = Tools.lookup(@route, "capped_index")

      # the page the read asks Ash for is limit + 1 (the extra row says there is more): at most max_page_size
      assert input["properties"]["limit"]["maximum"] == 2
      assert input["properties"]["limit"]["default"] == 2

      assert {:ok, %{"data" => data, "page" => %{"more" => true}}} = Call.run(a, @route, "capped_index", %{})
      assert length(data) == 2
      assert {:error, %{"code" => "invalid_argument"}} = Call.run(a, @route, "capped_index", %{"limit" => 3})
      assert Enum.sort(page_through(a, "capped_index", 2)) == Enum.sort(Enum.map(rows, & &1.id))
    end

    test "the cursor of a paged read is the id of the last row and nothing else", %{actor: a} do
      seed(Demo.McpRoute.Paged, 4)
      assert {:ok, %{"data" => data, "page" => %{"next" => next}}} = Call.run(a, @route, "paged_index", %{"limit" => 2})
      assert next == List.last(data)["id"]
      assert {:ok, _} = Ecto.UUID.cast(next)
    end
  end

  describe "an action that limits its own rows" do
    test "RED: a preparation that builds its own limit and sort has no tool and is reported; CONTROL: the action serves exactly its own rows to Ash", %{actor: a} do
      seed(Demo.McpRoute.Limited, 5)

      assert length(Ash.read!(Demo.McpRoute.Limited, actor: a, authorize?: true)) == 2

      {:ok, vocabulary} = Tools.vocabulary(@route)
      refute "limited_index" in Enum.map(vocabulary, & &1.name)
      assert {:ok, omitted} = Tools.omitted(@route)
      assert %{reason: :page_shape} = Enum.find(omitted, &(&1.name == "limited_index"))

      assert {:error, %{"code" => "forbidden"}} = Call.run(a, @route, "limited_index", %{})
      seed(Demo.McpRoute.Paged, 1)
      assert {:ok, %{"data" => [_ | _]}} = Call.run(a, @route, "paged_index", %{})
    end

    test "RED: a preparation that sets a limit only at run time is refused, never widened; CONTROL: Ash serves its two rows", %{actor: a} do
      seed(Demo.McpRoute.Sneaky, 5)

      assert length(Ash.read!(Demo.McpRoute.Sneaky, actor: a, authorize?: true)) == 2
      assert {:ok, %{name: "sneaky_index"}} = Tools.lookup(@route, "sneaky_index")

      assert {:error, %{"code" => "service_unavailable"} = error} = Call.run(a, @route, "sneaky_index", %{"limit" => 50})
      refute Map.has_key?(error, "data")
    end
  end
end
