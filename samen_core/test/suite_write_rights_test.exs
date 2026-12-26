defmodule Samen.SuiteWriteRightsTest do
  @moduledoc """
  Who may write what in the resources of the framework (`Samen.Transformers.SuiteWriteRights`): a create, update or destroy needs at
  least the member role unless the resource says why not, a state field changes only through the action that owns it, and the list in
  `priv/suite_rights.txt` says so for every resource and action. Every RED step pairs with a CONTROL.
  """
  use ExUnit.Case, async: false

  alias Samen.Policy.{BelowWriteFloor, Rights}
  alias Samen.Scopes.Primitives.{Notification, SearchIndex}
  alias SamenCore.Support.CrmScopeFixture.{Company, Person}
  alias SamenCore.Support.MeaningFixture
  alias SamenCore.Support.SuppressionFixture.{Send, Subscriber}

  @root Path.expand("../..", __DIR__)

  # The text of an app's own resource, which the generator writes.
  @an_apps_own "samen_core/lib/samen/gen/"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)
    on_exit(fn -> MeaningFixture.purge(SamenCore.PiiRedPath.UnclassifiedNonPii) end)
    {:ok, org: Ash.UUID.generate()}
  end

  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, kind: :tenant, plane: :tenant}
  defp create(resource, attrs, opts, action \\ :create), do: resource |> Ash.Changeset.for_create(action, attrs, opts) |> Ash.create()

  describe "the list" do
    test "says for every resource mounted here which role each action needs" do
      listed = Rights.listed()
      mounted = Rights.blocks(Rights.mounted([:samen_core]))
      assert length(mounted) > 50

      for {key, block} <- mounted do
        assert {key, block} in listed, "samen_core/priv/suite_rights.txt does not say this about #{key}:\n\n== #{key}\n#{block}\n"
      end
    end

    test "RED: a resource with another role for one action is not on it" do
      changed = compile(actions: "defaults([:read, create: :*])", policies: "policy action_type([:read, :create]) do\n authorize_if always()\n end")
      assert [{key, block}] = Rights.blocks([changed])
      assert block =~ "viewer: archived read\n  member: create\n"
      refute {key, block} in Rights.listed()
    end

    test "every write open below the member role is one the resource gives a reason for" do
      for resource <- Rights.mounted([:samen_core]), {name, type, floor} <- Rights.table(resource), type in [:create, :update, :destroy] do
        if floor in [:any, :viewer], do: assert(is_binary(Samen.Info.open_writes(resource)[name]), "#{inspect(resource)}.#{name} is open to #{floor}")
        if Keyword.has_key?(Samen.Info.open_writes(resource), name), do: assert(floor in [:any, :viewer], "#{inspect(resource)}.#{name} is not open")
      end
    end

    test "every resource the framework declares carries the marker that puts it under the rule" do
      declared =
        for lib <- ["samen_core/lib", "samen_web/lib"], path <- Path.wildcard(Path.join([@root, lib, "**/*.ex"])), not String.contains?(path, @an_apps_own), reduce: %{} do
          acc ->
            source = File.read!(path)
            uses = length(Regex.scan(~r/^\s+use Samen\.(?:Aggregate\.)?Resource,$/m, code(source)))
            marked = length(Regex.scan(~r/^\s+(?:framework|operator_plane): true,?$/m, code(source)))
            if uses > 0, do: Map.put(acc, Path.relative_to(path, @root), {uses, marked}), else: acc
        end

      assert map_size(declared) > 20
      # the fleet's tables belong to no organization: they carry the operator plane's marker instead
      for {path, {uses, marked}} <- declared, do: assert(uses == marked, "#{path}: #{uses} resources, #{marked} with `framework: true` or `operator_plane: true`")
    end
  end

  describe "the role" do
    test "RED: a viewer and an actor without a role write nothing; CONTROL: a member does", %{org: org} do
      for role <- [:viewer, nil] do
        assert {:error, %Ash.Error.Forbidden{}} = create(Company, %{org_id: org, name: "Acme"}, actor: actor(org, role))
      end

      assert {:ok, company} = create(Company, %{org_id: org, name: "Acme"}, actor: actor(org, :member))
      viewer = actor(org, :viewer)
      assert {:error, %Ash.Error.Forbidden{}} = company |> Ash.Changeset.for_update(:update, %{name: "B"}, actor: viewer) |> Ash.update()
      assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(company, actor: viewer)
      assert {:error, %Ash.Error.Forbidden{}} = Samen.Archival.archive(company, actor: viewer)
      assert [_] = Ash.read!(Company, actor: viewer)
    end

    test "CONTROL: the framework's own write says authorize?: false and needs no role", %{org: org} do
      assert {:ok, _} = create(Company, %{org_id: org, name: "Acme"}, authorize?: false)
    end

    test "RED: a bypass of the resource does not skip it; CONTROL: the same bypass lets a member through" do
      resource = compile(actions: "defaults([:read, create: :*])", policies: "bypass action(:create) do\n authorize_if always()\n end")
      table = Rights.table(resource)
      assert {:create, :create, :member} in table
      assert {:read, :read, :nobody} in table
    end

    test "a stricter policy of the resource stays in force" do
      assert {:create, :create, :admin} in Rights.table(SearchIndex)
      assert {:create, :create, :nobody} in Rights.table(Notification)
    end

    test "a job of AshOban is the framework's own work; the same action by the same actor is not" do
      context = fn private -> %{action: %{type: :update, name: :fire}, subject: %{context: %{private: private}}} end
      assert BelowWriteFloor.match?(nil, context.(%{ash_oban?: true}), []) == {:ok, false}
      assert BelowWriteFloor.match?(nil, context.(%{}), []) == {:ok, true}
    end

    test "an app's own resource keeps its own rules" do
      own = compile([actions: "defaults([:read, create: :*])", policies: "policy always() do\n authorize_if always()\n end"], false)
      assert {:create, :create, :any} in Rights.table(own)
    end

    test "a resource that says nothing of the framework is an app's own" do
      own = compile([actions: "defaults([:read, create: :*])", policies: "policy always() do\n authorize_if always()\n end"], false)
      policies = fn {:ok, state} -> length(Spark.Dsl.Transformer.get_entities(state, [:policies])) end
      state = Function.capture(own, :spark_dsl_config, 0).()
      silent = update_in(state, [[:samen], Access.key(:opts)], &Keyword.delete(&1, :framework))
      marked = Spark.Dsl.Transformer.set_option(state, [:samen], :framework, true)
      assert policies.(Samen.Transformers.SuiteWriteRights.transform(silent)) == policies.({:ok, state})
      # CONTROL
      assert policies.(Samen.Transformers.SuiteWriteRights.transform(marked)) == policies.({:ok, state}) + 1
    end

    test "the gate for an app's own resource takes the reason it gives, and names one that is not needed" do
      own = fn policies, samen, framework? -> compile([actions: "defaults([:read, create: :*])", policies: policies, samen: samen], framework?) end
      open = "policy always() do\n authorize_if always()\n end"
      floored = "policy always() do\n forbid_unless {Samen.Policy.RoleAtLeast, role: :member}\n authorize_if always()\n end"
      stale = ~s|open_writes(create: "a visitor writes")|
      all = &~s|open_writes(create: "#{&1}", archive: "#{&1}", restore: "#{&1}", destroy_permanently: "#{&1}")\n open_reads(read: "#{&1}", archived: "#{&1}")|
      problems = &Samen.ResourceGovernance.role_problems/1

      assert [_write, _read] = problems.(own.(open, "", false))
      assert [] = problems.(own.(open, all.("a visitor may"), false))
      assert [_write, _read] = problems.(own.(open, all.(" "), false))
      assert [] = problems.(own.(floored, "", false))
      assert [text] = problems.(own.(floored, stale, false))
      assert text =~ "names :create, which is open to no lower role"
      # CONTROL: a resource of the framework carries its roles by construction, and an app is not asked about it
      assert [] = problems.(own.(floored, stale, true))
    end

    test "a rule about one role is no floor for the others, and what only the aggregate actor may read is read by no person" do
      own = &compile([actions: "defaults([:read])", policies: "policy always() do\n #{&1}\n end"], false)
      assert {:read, :read, :owner} in Rights.table(own.("authorize_if actor_attribute_equals(:role, :owner)"))
      assert {:read, :read, :any} in Rights.table(own.("authorize_if actor_attribute_equals(:plane, :tenant)"))
      assert {:read, :read, :nobody} in Rights.table(own.("authorize_if Samen.Policy.AggregateActorOnly"))
    end
  end

  describe "the reading of a policy list" do
    test "a bypass that lets a role through ends it, one that does not leaves it to the others, and every other policy has to agree" do
      floor = fn policies ->
        {:read, :read, floor} = List.keyfind(Rights.table(compile([actions: "defaults([:read])", policies: policies], false)), :read, 0)
        floor
      end

      anybody = "policy always() do\n authorize_if always()\n end\n"
      nobody = "policy always() do\n forbid_if always()\n end\n"
      owner = "policy always() do\n authorize_if actor_attribute_equals(:role, :owner)\n end\n"
      bypass = &"bypass always() do\n authorize_if #{&1}\n end\n"

      assert floor.(bypass.("always()") <> nobody) == :any
      assert floor.(bypass.("never()") <> anybody) == :any
      assert floor.(bypass.("never()") <> nobody) == :nobody
      assert floor.(anybody <> owner) == :owner
      assert floor.(owner <> anybody) == :owner
      assert floor.(owner <> bypass.("always()")) == :owner
    end

    test "the first check that decides wins, and without one the policy refuses" do
      floor = fn checks ->
        table = Rights.table(compile([actions: "defaults([:read])", policies: "policy always() do\n #{checks}\n end"], false))
        {:read, :read, floor} = List.keyfind(table, :read, 0)
        floor
      end

      assert floor.("forbid_if always()\n authorize_if always()") == :nobody
      assert floor.("forbid_if never()\n authorize_if always()") == :any
      assert floor.("authorize_unless {Samen.Policy.RoleAtLeast, role: :member}") == :any
      assert floor.("authorize_unless always()\n forbid_unless {Samen.Policy.RoleAtLeast, role: :admin}\n authorize_if always()") == :admin
      assert floor.("authorize_if never()") == :nobody
    end
  end

  describe "what a resource says" do
    test "an action opened with a reason is open; RED: an unknown action or an empty reason does not compile" do
      open = &compile(actions: "defaults([:read, create: :*])", policies: "policy always() do\n authorize_if always()\n end", samen: &1)
      assert {:create, :create, :any} in Rights.table(open.(~s|open_writes(create: "a person makes their own")|))
      assert_raise Spark.Error.DslError, ~r/open_writes/, fn -> open.(~s|open_writes(craete: "a person makes their own")|) end
      assert_raise Spark.Error.DslError, ~r/open_writes/, fn -> open.(~s|open_writes(create: "")|) end
    end

    test "a state field is taken by its owner only; RED: an unknown field or action does not compile" do
      state = fn samen ->
        compile(
          actions: "defaults([:read, create: :*, update: :*])\n update :finish do\n accept [:stage]\n end",
          policies: "policy always() do\n authorize_if always()\n end",
          samen: samen
        )
      end

      owned = state.("owned_fields(stage: [:finish])")
      accepts = fn name -> :stage in Ash.Resource.Info.action(owned, name).accept end
      refute accepts.(:create) or accepts.(:update)
      assert accepts.(:finish)
      assert_raise Spark.Error.DslError, ~r/owned_fields/, fn -> state.("owned_fields(stgae: [:finish])") end
      assert_raise Spark.Error.DslError, ~r/owned_fields/, fn -> state.("owned_fields(stage: [:finsih])") end
    end

    test "RED: a resource of the framework without policies does not compile" do
      assert_raise Spark.Error.DslError, ~r/Ash.Policy.Authorizer/, fn -> MeaningFixture.compile!(body([]), :scratch, framework: true, authorizers: "[]") end
    end
  end

  describe "state fields of the framework's resources" do
    test "archived_at is set by archiving, not by a write that names it", %{org: org} do
      member = actor(org, :member)
      assert {:error, %Ash.Error.Invalid{}} = create(Person, %{org_id: org, display_name: "A", archived_at: DateTime.utc_now()}, actor: member)
      assert {:ok, person} = create(Person, %{org_id: org, display_name: "A"}, actor: member)
      assert {:error, _} = person |> Ash.Changeset.for_update(:update, %{archived_at: DateTime.utc_now()}, actor: member) |> Ash.update()
      assert {:ok, %{archived_at: %DateTime{}}} = Samen.Archival.archive(person, actor: member)
    end

    test "Send: the state, the times and the recipient of a message are not input of an update", %{org: org} do
      admin = actor(org, :admin)
      {:ok, subscriber} = create(Subscriber, %{org_id: org, email: "ada@example.test"}, actor: admin)
      {:ok, other} = create(Subscriber, %{org_id: org, email: "bea@example.test"}, actor: admin)

      for {field, value} <- [status: :delivered, sent_at: DateTime.utc_now(), queued_at: DateTime.utc_now(), idempotency_key: "k", provider_message_id: "m"] do
        assert {:error, %Ash.Error.Invalid{}} = create(Send, %{field => value, org_id: org, subscriber_id: subscriber.id}, [actor: admin, authorize?: false], :create_checked)
      end

      assert {:ok, send} = create(Send, %{org_id: org, subscriber_id: subscriber.id}, [actor: admin, authorize?: false], :create_checked)
      assert send.status == :queued

      for attrs <- [%{status: :delivered}, %{subscriber_id: other.id}, %{sent_at: DateTime.utc_now()}] do
        assert {:error, %Ash.Error.Invalid{}} = send |> Ash.Changeset.for_update(:update, attrs, actor: admin, authorize?: false) |> Ash.update()
      end
    end
  end

  defp code(source), do: Regex.replace(~r/@(?:module)?doc """.*?"""/s, source, "")

  defp compile(parts, framework? \\ true), do: MeaningFixture.compile!(body(parts), :scratch, framework: framework?, authorizers: "[Ash.Policy.Authorizer]")

  defp body(parts) do
    """
    samen do
      #{parts[:samen]}
    end

    attributes do
      attribute :stage, :string, public?: true, description: "How far the fixture has come."
    end

    actions do
      #{parts[:actions] || "defaults [:read]"}
    end

    #{if parts[:policies], do: "policies do\n#{parts[:policies]}\nend"}
    """
  end
end
