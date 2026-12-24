defmodule Demo.McpToolsTest do
  @moduledoc """
  The MCP tools generated from the `/api/help` source (`Samen.AI.Mcp.Tools`, `Schema`, `Call`): which tools a caller
  is listed, what a call reads and what it answers when it fails. Every refusal is paired with a control that the same
  tool is listed and runs for a caller who may use it.
  """
  use Demo.ApiCase, async: false
  import Samen.VaultTokenAssert

  alias Samen.AI.Mcp.{Call, Tools}
  alias Samen.Api.Help
  alias Samen.Api.Help.ErrorHints

  @router DemoWeb.Api.Router
  @scope_fixture Demo.ScopeFixture.Router
  @mcp_fixture Demo.McpFixture.Router

  # the actor the real key plug built for this key
  defp actor(raw), do: api_get("/orgs", raw).private.samen_api_actor

  defp fixture_actor(raw) do
    Plug.Test.conn(:get, "/gadgets")
    |> put_req_header("authorization", "Bearer " <> raw)
    |> Demo.ScopeFixture.Endpoint.call([])
    |> then(& &1.private.samen_api_actor)
  end

  defp bytes(result), do: :erlang.term_to_binary(result)

  defp names(actor, router \\ @router) do
    {:ok, tools} = Tools.list(actor, router)
    Enum.map(tools, & &1["name"])
  end

  describe "who is listed which tool" do
    test "RED: a key scoped identity:read is not listed contact_index and calling it is forbidden; CONTROL: crm:read lists and reads it" do
      org = mk_org("Scoped")
      mk_contact(org.id, %{display_name: "Listed"})
      {identity, _} = mk_api_key(org.id, scopes: %{"identity" => ["read"]})
      {crm, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})

      refute "contact_index" in names(actor(identity))
      assert {:error, %{"code" => "forbidden"}} = Call.run(actor(identity), @router, "contact_index", %{})

      assert "contact_index" in names(actor(crm))
      assert {:ok, %{"data" => [%{"display_name" => "Listed"}]}} = Call.run(actor(crm), @router, "contact_index", %{})
    end

    test "RED: a key with no scopes lists no tool and every call answers key_has_no_scopes; CONTROL: an all-scoped key lists tools" do
      org = mk_org("NoScopes")
      {empty, _} = mk_api_key(org.id, scopes: %{})
      {all, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      {:ok, vocabulary} = Tools.vocabulary(@router)

      assert names(actor(empty)) == []

      for spec <- vocabulary do
        args = if spec.route.type == :get, do: %{"id" => Ecto.UUID.generate()}, else: %{}
        assert {:error, %{"code" => "key_has_no_scopes"}} = Call.run(actor(empty), @router, spec.name, args)
      end

      assert names(actor(all)) == Enum.map(vocabulary, & &1.name)
    end

    test "RED: an org-B key's contact_index never returns org-A rows; CONTROL: the org-A key does" do
      org_a = mk_org("OrgA")
      org_b = mk_org("OrgB")
      a_row = mk_contact(org_a.id, %{display_name: "Only A"})
      {a_key, _} = mk_api_key(org_a.id, scopes: %{"crm" => ["read"]})
      {b_key, _} = mk_api_key(org_b.id, scopes: %{"crm" => ["read"]})

      assert {:ok, %{"data" => []}} = Call.run(actor(b_key), @router, "contact_index", %{})
      assert {:error, %{"code" => "not_found"}} = Call.run(actor(b_key), @router, "contact_get", %{"id" => a_row.id})

      assert {:ok, %{"data" => [%{"id" => id}]}} = Call.run(actor(a_key), @router, "contact_index", %{})
      assert id == a_row.id
      assert {:ok, %{"data" => %{"id" => ^id}}} = Call.run(actor(a_key), @router, "contact_get", %{"id" => a_row.id})
    end

    test "RED: a write route help lists for the admin writer is never an MCP tool; CONTROL: help lists it" do
      org = mk_org("Writer")
      {writer, _} = mk_api_key(org.id, minter_role: :admin, scopes: %{"fixture" => ["read", "write"]})
      writer_actor = fixture_actor(writer)

      {:ok, detail} = Help.resource(writer_actor, @scope_fixture, "gadget", prefix: "/fx")
      assert Enum.any?(detail["actions"], &(&1["name"] == "destroy" and &1["class"] == "write"))

      {:ok, vocabulary} = Tools.vocabulary(@scope_fixture)
      assert "gadget_index" in Enum.map(vocabulary, & &1.name)
      assert Enum.all?(vocabulary, &(&1.route.type in [:get, :index, :get_related, :relationship]))
      refute Enum.any?(names(writer_actor, @scope_fixture), &String.contains?(&1, "delete"))
      assert Enum.all?(vocabulary, &(&1.action.type == :read))
    end

    test "RED: a hidden tool name and an unknown one get byte-identical errors; CONTROL: a visible tool answers" do
      org = mk_org("Hidden")
      mk_contact(org.id)
      {crm, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      crm_actor = actor(crm)

      refute "user_index" in names(crm_actor)
      hidden = Call.run(crm_actor, @router, "user_index", %{})
      unknown = Call.run(crm_actor, @router, "no_such_tool", %{})

      assert {:error, %{"code" => "forbidden"}} = hidden
      assert bytes(hidden) == bytes(unknown)

      # bad arguments do not tell a hidden tool from an unknown one either
      assert bytes(Call.run(crm_actor, @router, "user_index", %{"bogus" => 1})) == bytes(unknown)

      assert {:ok, %{"data" => [_]}} = Call.run(crm_actor, @router, "contact_index", %{})
    end

    test "a related route is listed and runs under the same rule (fixture: a related route to an owner-only resource)" do
      org = mk_org("Related")
      sealed = Ash.Seed.seed!(Demo.HelpFixture.Sealed, %{name: "sealed row"})
      holder = Ash.Seed.seed!(Demo.HelpFixture.Holder, %{name: "holder", sealed_id: sealed.id})

      {owner, _} = mk_api_key(org.id, minter_role: :owner, scopes: %{"helpfx" => ["read"]})
      {member, _} = mk_api_key(org.id, minter_role: :member, scopes: %{"helpfx" => ["read"]})

      fx_actor = fn raw ->
        Plug.Test.conn(:get, "/holders") |> put_req_header("authorization", "Bearer " <> raw) |> Demo.HelpFixture.Endpoint.call([]) |> then(& &1.private.samen_api_actor)
      end

      name = "holder_get_related_sealed"
      assert name in names(fx_actor.(owner), Demo.HelpFixture.Router)
      refute name in names(fx_actor.(member), Demo.HelpFixture.Router)

      assert {:ok, %{"data" => [%{"name" => "sealed row"}]}} =
               Call.run(fx_actor.(owner), Demo.HelpFixture.Router, name, %{"id" => holder.id})

      assert {:error, %{"code" => "forbidden"}} = Call.run(fx_actor.(member), Demo.HelpFixture.Router, name, %{"id" => holder.id})
    end
  end

  describe "failures" do
    test "RED: a read that FAILED answers service_unavailable, never an empty page; CONTROL: a read that works answers a page" do
      org = mk_org("Failed")
      {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      a = actor(raw)

      assert {:error, %{"code" => "service_unavailable"}} = Call.run(a, @mcp_fixture, "failing_index", %{})
      assert {:ok, %{"data" => []}} = Call.run(a, @mcp_fixture, "fine_index", %{})
    end

    test "RED: a domain whose resources cannot be listed fails the list, not a shorter list; CONTROL: the host's router lists" do
      org = mk_org("Unlistable")
      {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      a = actor(raw)

      assert Tools.vocabulary(Demo.McpFixture.BrokenRouter) == {:error, :unavailable}
      assert Tools.list(a, Demo.McpFixture.BrokenRouter) == {:error, :unavailable}
      assert {:error, %{"code" => "service_unavailable"}} = Call.run(a, Demo.McpFixture.BrokenRouter, "contact_index", %{})

      assert {:ok, [_ | _]} = Tools.vocabulary(@router)
    end

    test "RED: a tool error carries the fixed hint, never the reason's detail; CONTROL: the reason does carry the detail" do
      org = mk_org("Hint")
      {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      a = actor(raw)

      assert {:error, error} = Call.run(a, @mcp_fixture, "failing_index", %{})
      assert error["hint"] == ErrorHints.hint_text("service_unavailable", "/api/help")
      assert error["help"] == "/api/help"
      assert Map.keys(error) |> Enum.sort() == ["code", "help", "hint"]
      refute Jason.encode!(error) =~ Demo.McpFixture.BoomRead.detail()

      # CONTROL: the failure underneath does carry the detail, so the refute above can fail
      assert {:error, reason} = Ash.read(Demo.McpFixture.Failing, actor: a, authorize?: true)
      assert inspect(reason) =~ Demo.McpFixture.BoomRead.detail()
    end

    test "every error code has its fixed hint (forbidden, not_found, invalid_argument, required)" do
      org = mk_org("Codes")
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      a = actor(raw)

      for {name, args, code} <- [
            {"user_index", %{}, "forbidden"},
            {"contact_get", %{"id" => Ecto.UUID.generate()}, "not_found"},
            {"contact_get", %{"id" => "not-a-uuid"}, "invalid_argument"},
            {"contact_index", %{"limit" => 201}, "invalid_argument"},
            {"contact_index", %{"limit" => "5"}, "invalid_argument"},
            {"contact_index", %{"bogus" => true}, "invalid_argument"},
            {"contact_get", %{}, "required"}
          ] do
        assert {:error, %{"code" => ^code, "hint" => hint}} = Call.run(a, @router, name, args)
        assert hint == ErrorHints.hint_text(code, "/api/help")
      end
    end
  end

  describe "the vocabulary" do
    test "RED: an unrepresentable input type omits the tool and is reported once; CONTROL: the guard finds none in this host" do
      name = Module.concat(__MODULE__, "FreshRouter#{System.unique_integer([:positive])}")

      Module.create(
        name,
        quote do
          @doc false
          def domains, do: [Demo.McpFixture.Domain]
        end,
        Macro.Env.location(__ENV__)
      )

      handler = "mcp-unrepresentable-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:samen, :core, :read, :error],
        fn _event, _measure, meta, _config -> send(test_pid, {:reported, meta[:read]}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, tools} = Tools.vocabulary(name)
      assert {:ok, _} = Tools.vocabulary(name)
      assert {:ok, [%{name: "odd_index", reason: :argument_type}]} = Tools.omitted(name)
      refute "odd_index" in Enum.map(tools, & &1.name)
      assert "fine_index" in Enum.map(tools, & &1.name)

      assert_received {:reported, :mcp_unrepresentable_input}
      refute_received {:reported, :mcp_unrepresentable_input}

      # the guard: nothing the host serves is omitted
      assert Tools.omitted(@router) == {:ok, []}
      assert Tools.omitted(@scope_fixture) == {:ok, []}
    end

    test "RED: a vocabulary computed without a fingerprint is never cached; CONTROL: one with a fingerprint is" do
      # `domains/0` raises on its odd calls (the fingerprint asks first) and answers on its even ones: the first call
      # computes the vocabulary of `Demo.McpFixture.Domain`, the next of `Demo.McpRoute.Domain`.
      broken = Module.concat(__MODULE__, "NoFingerprint#{System.unique_integer([:positive])}")
      counter = {__MODULE__, broken}
      :persistent_term.put(counter, :counters.new(1, []))

      Module.create(
        broken,
        quote do
          @doc false
          def domains do
            c = :persistent_term.get(unquote(Macro.escape(counter)))
            :counters.add(c, 1, 1)
            n = :counters.get(c, 1)
            cond do
              rem(n, 2) == 1 -> raise "no domains yet"
              n == 2 -> [Demo.McpFixture.Domain]
              true -> [Demo.McpRoute.Domain]
            end
          end
        end,
        Macro.Env.location(__ENV__)
      )

      assert {:ok, first} = Tools.vocabulary(broken)
      assert "fine_index" in Enum.map(first, & &1.name)
      assert {:ok, second} = Tools.vocabulary(broken)
      assert "part_index" in Enum.map(second, & &1.name)
      refute "fine_index" in Enum.map(second, & &1.name)

      stable = Module.concat(__MODULE__, "Stable#{System.unique_integer([:positive])}")
      Module.create(stable, quote(do: def(domains, do: [Demo.McpFixture.Domain])), Macro.Env.location(__ENV__))
      assert {:ok, a} = Tools.vocabulary(stable)
      assert {:ok, ^a} = Tools.vocabulary(stable)
      assert :persistent_term.get({Tools, stable}, nil) != nil
    end

    test "tool names are unique and well formed, and stable whoever asks" do
      {:ok, vocabulary} = Tools.vocabulary(@router)
      names = Enum.map(vocabulary, & &1.name)

      assert names == Enum.uniq(names)
      assert Enum.all?(names, &(&1 =~ ~r/\A[a-z0-9_]{1,64}\z/))
      assert ["contact_get", "contact_index" | _] = names

      org = mk_org("Stable")
      {empty, _} = mk_api_key(org.id, scopes: %{})
      assert {:ok, ^vocabulary} = Tools.vocabulary(@router)
      assert {:ok, %{name: "contact_index"}} = Tools.lookup(@router, "contact_index")
      assert Tools.lookup(@router, "no_such_tool") == :not_found
      assert names(actor(empty)) == []
    end

    test "a listed tool says what it is: read-only annotations, a closed input schema, the page bounds" do
      org = mk_org("Entry")
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      {:ok, tools} = Tools.list(actor(raw), @router)

      index = Enum.find(tools, &(&1["name"] == "contact_index"))
      get = Enum.find(tools, &(&1["name"] == "contact_get"))

      assert index["annotations"]["readOnlyHint"] == true
      assert index["annotations"]["destructiveHint"] == false
      assert index["annotations"]["idempotentHint"] == true
      assert index["annotations"]["openWorldHint"] == false

      assert %{"type" => "object", "additionalProperties" => false, "properties" => props} = index["inputSchema"]
      assert Map.keys(props) |> Enum.sort() == ["after", "limit"]
      # the action pages up to 200 rows; the read asks for one more than the page, so the largest page is 199
      assert props["limit"]["maximum"] == 199 and props["limit"]["default"] == 50

      assert get["inputSchema"]["required"] == ["id"]
      assert get["inputSchema"]["properties"]["id"]["format"] == "uuid"
      assert index["description"] != ""
    end

    test "a conditional route says so in the description; an unconditional one does not" do
      org = mk_org("Conditional")
      {raw, _} = mk_api_key(org.id, scopes: %{"helpfx" => ["read"]})

      fx = Plug.Test.conn(:get, "/holders") |> put_req_header("authorization", "Bearer " <> raw) |> Demo.HelpFixture.Endpoint.call([]) |> then(& &1.private.samen_api_actor)
      {:ok, tools} = Tools.list(fx, Demo.HelpFixture.Router)

      filtered = Enum.find(tools, &(&1["name"] == "filtered_index"))
      holder = Enum.find(tools, &(&1["name"] == "holder_index"))
      assert filtered["description"] =~ "Returns only the records this key may see."
      refute holder["description"] =~ "Returns only the records this key may see."
    end

    test "Schema.validate refuses an unknown key, a missing required key and a value of the wrong type" do
      {:ok, %{input: schema}} = Tools.lookup(@mcp_fixture, "fine_get")
      assert Samen.AI.Mcp.Schema.validate(schema, %{"id" => Ecto.UUID.generate(), "q" => "x"}) == :ok
      assert Samen.AI.Mcp.Schema.validate(schema, %{"q" => "x"}) == {:error, :required}
      assert Samen.AI.Mcp.Schema.validate(schema, %{"id" => Ecto.UUID.generate(), "q" => 5}) == {:error, :invalid_argument}
      assert Samen.AI.Mcp.Schema.validate(schema, %{"id" => Ecto.UUID.generate(), "z" => 5}) == {:error, :invalid_argument}
      assert Samen.AI.Mcp.Schema.validate(schema, "not a map") == {:error, :invalid_argument}
    end
  end

  describe "paging" do
    test "RED: a keyset cursor carries only the id, no vault token; CONTROL: paging by it visits every row once" do
      org = mk_org("Cursor")
      rows = for n <- 1..5, do: mk_contact(org.id, %{display_name: "Row #{n}"})
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      a = actor(raw)

      {seen, cursors} = page_through(a, nil, [], [])

      assert Enum.sort(seen) == Enum.sort(Enum.map(rows, & &1.id))
      assert length(cursors) == 2
      # the cursor IS an id and nothing else
      assert Enum.all?(cursors, &(&1 in seen))

      for cursor <- cursors do
        refute_vault_token(cursor, "the cursor carries a vault token")
        assert {:ok, _} = Ecto.UUID.cast(cursor)
      end

      assert {:error, %{"code" => "invalid_argument"}} = Call.run(a, @router, "contact_index", %{"after" => "vt_" <> String.duplicate("a", 32)})
    end
  end

  defp page_through(actor, after_cursor, seen, cursors) do
    args = if after_cursor, do: %{"limit" => 2, "after" => after_cursor}, else: %{"limit" => 2}
    {:ok, %{"data" => data, "page" => page}} = Call.run(actor, @router, "contact_index", args)
    seen = seen ++ Enum.map(data, & &1["id"])

    case page do
      %{"more" => true, "next" => next} -> page_through(actor, next, seen, cursors ++ [next])
      %{"more" => false, "next" => nil} -> {seen, cursors}
    end
  end

  describe "the help source" do
    test "Help.resource with delivery: :mcp reads every PII field masked on every plane; CONTROL: the default says clear for a tenant key" do
      org = mk_org("Delivery")
      {tenant, _} = mk_api_key(org.id, plane: :tenant, scopes: %{"crm" => ["read"]})
      {operator, _} = mk_api_key(org.id, plane: :operator, scopes: %{"crm" => ["read"]})
      pii = fn detail -> for f <- detail["fields"], f["pii"], into: %{}, do: {f["name"], f["delivery"]} end

      {:ok, default} = Help.resource(actor(tenant), @router, "contact")
      assert pii.(default) == %{"dob" => "clear", "emails" => "clear", "full_name" => "clear", "x_passport" => "clear"}

      for raw <- [tenant, operator] do
        {:ok, mcp} = Help.resource(actor(raw), @router, "contact", delivery: :mcp)
        assert pii.(mcp) == %{"dob" => "masked", "emails" => "masked", "full_name" => "masked", "x_passport" => "masked"}
        assert Enum.find(mcp["fields"], &(&1["name"] == "display_name"))["delivery"] == "clear"
      end
    end

    test "Help.allowed/2 is the survey the description is built from; shown_attributes/1 is the serializer's list" do
      org = mk_org("Allowed")
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})

      assert [%{type: "contact", resource: Demo.Crm.Contact, allowed: allowed}] = Help.allowed(actor(raw), @router)
      assert allowed |> Enum.map(& &1.route.type) |> Enum.sort() == [:get, :index]
      assert Help.allowed(nil, @router) == []

      shown = Help.shown_attributes(Demo.Crm.Contact) |> Enum.map(& &1.name)
      assert shown == Enum.sort([:id, :display_name, :active, :full_name, :emails, :dob, :x_club, :x_passport])
    end

    test "ErrorHints.hint_text/2 answers the fixed table, the invalid_ family and the generic sentence" do
      assert ErrorHints.hint_text("forbidden", "/h") =~ "GET /h lists the actions"
      assert ErrorHints.hint_text("invalid_whatever", "/h") =~ "The request was not valid"
      assert ErrorHints.hint_text("no_such_code", "/h") =~ "The request failed"
      assert ErrorHints.hint_text(nil, "/h") =~ "The request failed"
    end
  end
end
