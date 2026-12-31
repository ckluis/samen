defmodule Demo.McpBoundsTest do
  @moduledoc """
  What a generated MCP read may cost the data layer and the log. A paged read never asks for a count the tool does not
  serve; a to-one related route reads at most one destination row however many the data holds; a read whose row cap
  appears only at call time is reported once per tool, not once per call.
  """
  use Demo.ApiCase, async: false

  alias Samen.AI.Mcp.Call

  @route Demo.McpBound.Router

  setup do
    org = mk_org("Bounds#{System.unique_integer([:positive])}")
    {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
    %{actor: api_get("/orgs", raw).private.samen_api_actor}
  end

  defp insert_row(name, owner_id \\ nil) do
    id = if owner_id, do: Ecto.UUID.dump!(owner_id), else: nil

    %{rows: [[uuid]]} =
      Demo.Repo.query!(
        "INSERT INTO ido_org (ido_name, ido_org_id, ido_inserted_at, ido_updated_at) VALUES ($1, $2, now(), now()) RETURNING ido_id",
        [name, id]
      )

    Ecto.UUID.load!(uuid)
  end

  # Every query the repo runs on `ido_org` while `fun` runs: `{sql, rows}`.
  defp watch_queries(fun) do
    handler = "mcp-bounds-#{System.unique_integer([:positive])}"
    pid = self()

    :telemetry.attach(
      handler,
      [:demo, :repo, :query],
      fn _e, _m, meta, _c ->
        if is_binary(meta[:query]) and meta.query =~ "ido_org",
          do: send(pid, {:query, meta.query, with({:ok, %{num_rows: n}} <- meta.result, do: n)})
      end,
      nil
    )

    try do
      # the rows of these resources are of no organization of the key, which row-level security would leave out
      result = Samen.RowSecurity.across("a test", fun)
      {result, drain([])}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain(acc) do
    receive do
      {:query, sql, rows} -> drain([{sql, rows} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "a paged read" do
    test "RED: a list whose pagination counts by default runs no count query; CONTROL: Ash's own read of it does", %{actor: a} do
      for i <- 1..5, do: insert_row("row #{i}")

      {{:ok, %{"data" => data, "page" => %{"more" => true}}}, queries} =
        watch_queries(fn -> Call.run(a, @route, "counted_index", %{"limit" => 2}) end)

      assert length(data) == 2
      assert queries != []
      refute Enum.any?(queries, fn {sql, _} -> sql =~ ~r/count\(/i end), "a count query ran: #{inspect(queries)}"

      {_page, control} = watch_queries(fn -> Ash.read!(Demo.McpBound.Counted, actor: a, page: [limit: 2]) end)
      assert Enum.any?(control, fn {sql, _} -> sql =~ ~r/count\(/i end)
    end
  end

  describe "a to-one related route" do
    test "RED: it reads at most two destination rows and serves one, the first by id, when the data holds several; CONTROL: the rows are there and Ash's own load reads them all", %{actor: a} do
      owner = %{id: insert_row("owner")}
      for i <- 1..4, do: insert_row("dest #{i}", owner.id)

      {{:ok, %{"data" => data}}, queries} =
        watch_queries(fn -> Call.run(a, @route, "bound_owner_get_related_row", %{"id" => owner.id}) end)

      assert [%{"name" => name}] = data
      row_reads = for {sql, rows} <- queries, sql =~ "SELECT", do: rows
      assert row_reads != [] and Enum.all?(row_reads, &(&1 <= 2)), "destination rows read: #{inspect(queries)}"

      {{:ok, %{"data" => ids}}, _} =
        watch_queries(fn -> Call.run(a, @route, "bound_owner_relationship_row", %{"id" => owner.id}) end)

      assert length(ids) == 1

      {loaded, control} =
        watch_queries(fn -> Demo.McpBound.Owner |> Ash.get!(owner.id, actor: a) |> Ash.load!(:row, actor: a) end)

      assert loaded.row.name =~ "dest"
      assert Enum.any?(control, fn {_sql, rows} -> rows == 4 end), "control read: #{inspect(control)}"
      assert name =~ "dest"
    end
  end

  describe "a read whose row cap appears only at call time" do
    test "RED: it is reported once per tool, not once per call; CONTROL: the first call is reported and every call answers the fixed error" do
      router = Module.concat(__MODULE__, "FreshRouter#{System.unique_integer([:positive])}")
      Module.create(router, quote(do: def(domains, do: [Demo.McpRoute.Domain])), Macro.Env.location(__ENV__))

      Ash.DataLayer.Ets.stop(Demo.McpRoute.Sneaky)
      org = mk_org("Once#{System.unique_integer([:positive])}")
      {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      a = api_get("/orgs", raw).private.samen_api_actor

      handler = "mcp-once-#{System.unique_integer([:positive])}"
      pid = self()
      :telemetry.attach(handler, [:samen, :core, :read, :error], fn _e, _m, meta, _c -> send(pid, {:reported, meta[:read]}) end, nil)
      on_exit(fn -> :telemetry.detach(handler) end)

      for _ <- 1..3 do
        assert {:error, %{"code" => "service_unavailable"}} = Call.run(a, router, "sneaky_index", %{})
      end

      assert_received {:reported, :mcp_call_unpageable}
      refute_received {:reported, :mcp_call_unpageable}
    end
  end
end
