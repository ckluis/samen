defmodule Demo.McpWireTest do
  @moduledoc """
  What a generated MCP tool puts on the wire. A value goes through its attribute's Ash type to a JSON-safe value; a type
  that cannot be represented has no tool (never a crash at call time); a shown string that looks like a vault token is
  masked on its own and reported once, and the rest of the page is served; a field the caller may not read is left out.
  """
  use Demo.ApiCase, async: false

  import Samen.VaultTokenAssert

  alias Samen.AI.Mcp.{Call, Tools}

  @route Demo.McpRoute.Router
  @mask Samen.Masked.mask()
  @token "vt_0123456789abcdef0123456789abcdef"

  setup do
    Enum.each([Demo.McpRoute.Wire, Demo.McpRoute.Opaque, Demo.McpRoute.Guarded], &Ash.DataLayer.Ets.stop/1)
    org = mk_org("Wire#{System.unique_integer([:positive])}")
    %{org: org}
  end

  defp actor_for(org, opts \\ []) do
    {raw, _} = mk_api_key(org.id, [scopes: %{"all" => ["read"]}] ++ opts)
    api_get("/orgs", raw).private.samen_api_actor
  end

  defp report_pid(read) do
    handler = "mcp-wire-#{System.unique_integer([:positive])}"
    pid = self()

    :telemetry.attach(handler, [:samen, :core, :read, :error], fn _e, _m, meta, _c -> send(pid, {:reported, meta[:read]}) end, nil)
    on_exit(fn -> :telemetry.detach(handler) end)
    read
  end

  describe "values go through the attribute's type" do
    test "RED: a case-insensitive string, date, datetime, decimal, atom and list are served as JSON values; CONTROL: a plain string is", %{org: org} do
      Ash.Seed.seed!(Demo.McpRoute.Wire, %{
        ci: Ash.CiString.new("MiXeD"),
        on: ~D[2026-11-28],
        at: ~U[2026-11-28 10:00:00Z],
        amount: Decimal.new("12.50"),
        kind: :alpha,
        tags: ["a", "b"],
        note: "plain"
      })

      assert {:ok, %{"data" => [row]} = result} = Call.run(actor_for(org), @route, "wire_index", %{})

      assert Map.drop(row, ["id"]) == %{
               "ci" => "MiXeD",
               "on" => "2026-11-28",
               "at" => "2026-11-28T10:00:00Z",
               "amount" => "12.50",
               "kind" => "alpha",
               "tags" => ["a", "b"],
               "note" => "plain"
             }

      assert {:ok, _json} = Jason.encode(result)
    end

    test "RED: a shown attribute of a type no JSON value comes from leaves the tool out, reported; CONTROL: the wire tool is listed", %{org: org} do
      {:ok, vocabulary} = Tools.vocabulary(@route)
      assert "wire_index" in Enum.map(vocabulary, & &1.name)
      refute "opaque_index" in Enum.map(vocabulary, & &1.name)

      {:ok, omitted} = Tools.omitted(@route)
      assert %{reason: :attribute_type} = Enum.find(omitted, &(&1.name == "opaque_index"))

      Ash.Seed.seed!(Demo.McpRoute.Opaque, %{blob: {1, 2}})
      assert {:error, %{"code" => "forbidden"}} = Call.run(actor_for(org), @route, "opaque_index", %{})
    end
  end

  describe "a shown string that looks like a vault token" do
    test "RED: the field is masked, the event is reported once, value-free, and the rest of the page is served; CONTROL: clean rows are served as they are", %{org: org} do
      report_pid(:mcp_vault_token_shown)
      Ash.Seed.seed!(Demo.McpRoute.Wire, %{note: "keep #{@token} safe", tags: ["ok", @token], kind: :alpha})
      Ash.Seed.seed!(Demo.McpRoute.Wire, %{note: "also #{@token}", kind: :beta})
      Ash.Seed.seed!(Demo.McpRoute.Wire, %{note: "clean row", tags: ["fine"], kind: :alpha})

      assert {:ok, %{"data" => rows} = result} = Call.run(actor_for(org), @route, "wire_index", %{})
      assert length(rows) == 3

      by_note = Map.new(rows, &{&1["note"], &1})
      assert Map.fetch!(by_note, "clean row")["tags"] == ["fine"]
      assert Enum.count(rows, &(&1["note"] == @mask)) == 2
      assert Enum.any?(rows, &(&1["tags"] == ["ok", @mask]))

      refute_vault_token(Jason.encode!(result), "a token-shaped value reached the page")

      assert_received {:reported, :mcp_vault_token_shown}
      refute_received {:reported, :mcp_vault_token_shown}
    end
  end

  describe "a shown string that only contains vt_" do
    test "RED: an event id is served as it is and the page is not refused; CONTROL: a real token in the same page is masked", %{org: org} do
      report_pid(:mcp_vault_token_shown)
      Ash.Seed.seed!(Demo.McpRoute.Wire, %{note: "evt_123", tags: ["evt_9"], kind: :alpha})
      Ash.Seed.seed!(Demo.McpRoute.Wire, %{note: "has #{@token}", kind: :beta})

      assert {:ok, %{"data" => rows} = result} = Call.run(actor_for(org), @route, "wire_index", %{})
      by_kind = Map.new(rows, &{&1["kind"], &1})
      assert by_kind["alpha"]["note"] == "evt_123"
      assert by_kind["alpha"]["tags"] == ["evt_9"]
      assert by_kind["beta"]["note"] == @mask
      refute_vault_token(Jason.encode!(result), "a token-shaped value reached the page", boundary: true)

      assert_received {:reported, :mcp_vault_token_shown}
      refute_received {:reported, :mcp_vault_token_shown}
    end
  end

  describe "a field the caller may not read" do
    test "RED: a forbidden field is left out of the row, not served as a value; CONTROL: an owner gets it", %{org: org} do
      Ash.Seed.seed!(Demo.McpRoute.Guarded, %{name: "g", owner_note: "owner only"})

      assert {:ok, %{"data" => [member_row]}} = Call.run(actor_for(org, minter_role: :member), @route, "guarded_index", %{})
      refute Map.has_key?(member_row, "owner_note")
      assert member_row["name"] == "g"

      assert {:ok, %{"data" => [owner_row]}} = Call.run(actor_for(org, minter_role: :owner), @route, "guarded_index", %{})
      assert owner_row["owner_note"] == "owner only"
    end
  end

  describe "the final scrub is a belt behind every other check" do
    test "RED: an id that looks like a vault token cannot be served in a page: its cursor holds it, so the page is refused; CONTROL: a clean id is served", %{org: org} do
      Ash.DataLayer.Ets.stop(Demo.McpToken.Coded)
      a = actor_for(org)

      Ash.Seed.seed!(Demo.McpToken.Coded, %{code: "clean-id"})
      assert {:ok, %{"data" => [%{"id" => "clean-id"}]}} = Call.run(a, Demo.McpToken.Router, "coded_index", %{})

      report_pid(:api_cursor_guard)
      Ash.Seed.seed!(Demo.McpToken.Coded, %{code: @token})
      assert {:error, %{"code" => "invalid_argument"} = error} = Call.run(a, Demo.McpToken.Router, "coded_index", %{})
      refute_vault_token(inspect(error), "the refusal carries the token")
      assert_received {:reported, :api_cursor_guard}
    end

    test "RED: an id that looks like a vault token cannot be served by a read of one record: the final scrub refuses it; CONTROL: a clean id is served", %{org: org} do
      Ash.DataLayer.Ets.stop(Demo.McpToken.Coded)
      a = actor_for(org)

      Ash.Seed.seed!(Demo.McpToken.Coded, %{code: "clean-id"})
      assert {:ok, %{"data" => %{"id" => "clean-id"}}} = Call.run(a, Demo.McpToken.Router, "coded_get", %{"id" => "clean-id"})

      report_pid(:mcp_seal_refused)
      Ash.Seed.seed!(Demo.McpToken.Coded, %{code: @token})
      assert {:error, %{"code" => "generic"} = error} = Call.run(a, Demo.McpToken.Router, "coded_get", %{"id" => @token})
      refute_vault_token(inspect(error), "the refusal carries the token")
      assert_received {:reported, :mcp_seal_refused}
    end

    test "RED: a tool list whose entry carries a vault token is refused whole; CONTROL: a list without one is returned", %{org: org} do
      a = actor_for(org)

      assert {:error, :pii_egress_refused} = Tools.list(a, Demo.McpText.Router)
      assert {:ok, [_ | _]} = Tools.list(a, @route)
    end
  end
end
