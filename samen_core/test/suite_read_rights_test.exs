defmodule Samen.SuiteReadRightsTest do
  @moduledoc """
  Who may read what in the resources of the framework (`Samen.Transformers.SuiteReadRights`): a read needs a role in the
  organization, what people wrote to each other and what an agent did need at least the member role, so does a reveal action next
  to its grant, and the fleet's tables answer the operator plane only. Every RED step pairs with a CONTROL.
  """
  use ExUnit.Case, async: false

  @behaviour Samen.Reveal.Grant

  alias Samen.Policy.{BelowReadFloor, OutsideOperatorPlane, Rights}
  alias SamenCore.Support.CrmScopeFixture.{Company, Person}
  alias SamenCore.Support.{FleetFixture, MailboxFixture, MeaningFixture}
  alias SamenCore.Support.SuppressionFixture.{Send, Subscriber}

  # what a viewer does not read
  @from_member [
    MailboxFixture.Connection,
    MailboxFixture.MailMessage,
    Samen.AI.Agent.FoldSource,
    Samen.AI.Agent.Run,
    Samen.AI.Agent.Turn,
    Samen.Replay.Frame,
    Samen.Replay.Session
  ]

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)
    before = Application.get_env(:samen_core, :reveal_grant)
    Application.put_env(:samen_core, :reveal_grant, __MODULE__)

    on_exit(fn ->
      MeaningFixture.purge(SamenCore.PiiRedPath.UnclassifiedNonPii)
      if before, do: Application.put_env(:samen_core, :reveal_grant, before), else: Application.delete_env(:samen_core, :reveal_grant)
    end)

    {:ok, org: Ash.UUID.generate()}
  end

  # who holds a grant in the test at hand
  @impl true
  def granted?(%Samen.Reveal.Context{actor: %{id: id}}), do: id in Process.get(:granted, [])
  def granted?(_context), do: false

  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, kind: :tenant, plane: :tenant}
  defp create(resource, attrs, opts, action \\ :create), do: resource |> Ash.Changeset.for_create(action, attrs, opts) |> Ash.create()

  describe "the role" do
    test "RED: a person without a role in the organization reads nothing; CONTROL: a viewer reads a business record", %{org: org} do
      {:ok, _} = create(Company, %{org_id: org, name: "Acme"}, actor: actor(org, :member))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Company, actor: actor(org, nil))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Company, actor: Map.delete(actor(org, nil), :role))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Company, actor: nil)
      assert {:ok, [%{name: "Acme"}]} = Ash.read(Company, actor: actor(org, :viewer))
      assert {:ok, []} = Ash.read(Company, actor: actor(Ash.UUID.generate(), :viewer))
      assert {:ok, [_]} = Ash.read(Ash.Query.set_tenant(Company, nil), authorize?: false)
    end

    test "RED: a viewer reads no mailbox, no agent run and no replay; CONTROL: a member does", %{org: org} do
      for resource <- @from_member do
        assert {:error, %Ash.Error.Forbidden{}} = Ash.read(resource, actor: actor(org, :viewer)), inspect(resource)
        assert {:ok, []} = Ash.read(resource, actor: actor(org, :member)), inspect(resource)
      end
    end

    test "every resource mounted here answers no read and no generic action without a role, unless it says why" do
      for resource <- Rights.mounted([:samen_core]), {name, type, floor} <- Rights.table(resource), type in [:read, :action] do
        open? = is_binary(Samen.Info.open_reads(resource)[name])
        assert floor != :any or open?, "#{inspect(resource)}.#{name} is open to an actor without a role"
        assert floor == :any or not open?, "#{inspect(resource)}.#{name} is not open"
      end

      for resource <- @from_member, {name, :read, floor} <- Rights.table(resource), do: assert(floor in [:member, :nobody], "#{inspect(resource)}.#{name}")
    end

    test "a job of AshOban is the framework's own work; the same action by the same actor is not" do
      context = fn private -> %{action: %{type: :read, name: :due}, subject: %{context: %{private: private}}} end
      assert BelowReadFloor.match?(nil, context.(%{ash_oban?: true}), []) == {:ok, false}
      assert BelowReadFloor.match?(nil, context.(%{}), []) == {:ok, true}
      assert BelowReadFloor.match?(nil, %{action: %{type: :update, name: :update}}, []) == {:ok, false}
    end

    test "an app's own resource keeps its own rules" do
      own = compile(false, actions: "defaults([:read])", policies: "policy always() do\n authorize_if always()\n end")
      assert {:read, :read, :any} in Rights.table(own)
    end
  end

  describe "a reveal action" do
    test "RED: a viewer with a grant is refused; CONTROL: a member with a grant is answered, one without is not", %{org: org} do
      {:ok, person} = create(Person, %{org_id: org, display_name: "Ada"}, actor: actor(org, :member))
      viewer = actor(org, :viewer)
      member = actor(org, :member)
      Process.put(:granted, [viewer.id, member.id])

      assert {:error, %Ash.Error.Forbidden{}} = reveal(person, viewer)
      assert {:ok, _} = reveal(person, member)
      assert {:error, %Ash.Error.Forbidden{}} = reveal(person, %{member | role: nil})
      assert {:error, _} = reveal(person, actor(org, :member))
    end

    test "each one mounted here needs at least the member role" do
      floors = for resource <- Rights.mounted([:samen_core]), name <- Samen.Pii.Info.reveal_actions(resource), {^name, _, floor} <- Rights.table(resource), do: floor
      assert length(floors) > 5
      assert Enum.uniq(floors) == [:member]
    end
  end

  describe "a table of the operator plane" do
    test "RED: no person of an organization reaches it, an owner included; CONTROL: the fleet's administrator does", %{org: org} do
      admin = Samen.Fleet.AdminActor.new("operator-1")
      attrs = %{slug: "acme", display_name: "Acme", mode: :manual, registered_at: DateTime.utc_now()}

      for role <- [:owner, :admin, :member, :viewer, nil] do
        assert {:error, %Ash.Error.Forbidden{}} = Ash.read(FleetFixture.App, actor: actor(org, role))
        assert {:error, %Ash.Error.Forbidden{}} = create(FleetFixture.App, attrs, actor: actor(org, role))
      end

      assert {:ok, _} = create(FleetFixture.App, attrs, actor: admin)
      assert {:ok, [_]} = Ash.read(FleetFixture.App, actor: admin)
    end

    test "RED: an enrollment token is not consumed by an actor of an organization", %{org: org} do
      admin = Samen.Fleet.AdminActor.new("operator-1")

      attrs = %{token_digest: "d", app_slug: "acme", display_name: "Acme", expires_at: DateTime.add(DateTime.utc_now(), 3600)}
      {:ok, token} = create(FleetFixture.EnrollmentToken, attrs, actor: admin)
      consume = fn opts -> token |> Ash.Changeset.for_update(:consume, %{consumed_at: DateTime.utc_now()}, opts) |> Ash.update() end
      assert {:error, %Ash.Error.Forbidden{}} = consume.(actor: actor(org, :owner))
      assert {:ok, %{consumed_at: %DateTime{}}} = consume.(authorize?: false)
    end

    test "who counts as the operator plane" do
      inside = [
        struct(Samen.OperatorPlane.Actor, operator_role: :operator_support),
        Samen.Fleet.AdminActor.new("operator-1"),
        Samen.Fleet.HeartbeatActor.new(Ash.UUID.generate()),
        Samen.Aggregate.Actor.new()
      ]

      for actor <- inside, do: assert(OutsideOperatorPlane.match?(actor, %{}, []) == {:ok, false}, inspect(actor))
      impersonating = %{actor(Ash.UUID.generate(), :member) | kind: :operator, plane: :operator}
      for actor <- [nil, actor("o", :owner), impersonating], do: assert(OutsideOperatorPlane.match?(actor, %{}, []) == {:ok, true}, inspect(actor))
    end

    test "the list names it as the operator plane's" do
      assert [{"Fleet.App", "  operator plane only: create read update"}] = Rights.blocks([FleetFixture.App])
      assert {"Fleet.App", "  operator plane only: create read update"} in Rights.listed()
      assert FleetFixture.App in Rights.mounted([:samen_core])
    end

    test "RED: the marker without policies, or next to `framework: true`, does not compile" do
      marked = fn opts -> MeaningFixture.compile!("samen do\n operator_plane(true)\nend\nactions do\n defaults [:read]\nend", :scratch, opts) end
      assert_raise Spark.Error.DslError, ~r/Ash.Policy.Authorizer/, fn -> marked.(authorizers: "[]") end
      assert_raise Spark.Error.DslError, ~r/exclude each other/, fn -> marked.(framework: true) end
      assert Samen.Info.operator_plane?(marked.(authorizers: "[Ash.Policy.Authorizer]"))
    end
  end

  describe "what a resource says" do
    test "RED: an unknown action, a write or an empty reason in open_reads does not compile; CONTROL: an action with its reason is open" do
      open = &compile(true, actions: "defaults([:read, create: :*])", policies: "policy always() do\n authorize_if always()\n end", samen: "open_reads(#{&1})")
      assert {:read, :read, :any} in Rights.table(open.(~s|read: "a public page has no actor"|))
      for wrong <- [~s|raed: "a public page has no actor"|, ~s|create: "a public page has no actor"|, ~s|read: " "|], do: assert_raise(Spark.Error.DslError, ~r/open_reads/, fn -> open.(wrong) end)
    end

    test "read_role raises the floor of every read" do
      policies = "policy always() do\n authorize_if always()\n end"
      table = fn samen -> Rights.table(compile(true, actions: "defaults([:read])", policies: policies, samen: samen)) end
      assert {:read, :read, :viewer} in table.("")
      assert {:read, :read, :member} in table.("read_role(:member)")
    end
  end

  describe "the engine's records of a mailing" do
    test "RED: no actor writes a send, an owner included; CONTROL: the engine's function does, for a member of the organization", %{org: org} do
      {:ok, subscriber} = create(Subscriber, %{org_id: org, email: "ada@example.test"}, actor: actor(org, :member))
      attrs = %{org_id: org, subscriber_id: subscriber.id}
      owner = actor(org, :owner)
      assert {:error, %Ash.Error.Forbidden{}} = create(Send, attrs, [actor: owner], :create_checked)

      sends = fn actor -> Samen.Scopes.Marketing.Sends.create(Send, %Samen.Scope{actor: actor}, attrs) end
      for refused <- [actor(org, :viewer), actor(org, nil), actor(Ash.UUID.generate(), :owner), nil], do: assert({:error, %Ash.Error.Forbidden{}} = sends.(refused))
      assert {:ok, %{status: :queued} = send} = sends.(actor(org, :member))
      SamenCore.Support.SuiteSwitch.off!([:marketing])
      assert {:error, %Ash.Error.Forbidden{}} = sends.(actor(org, :member))
      SamenCore.Support.SuiteSwitch.on!()
      assert {:error, %Ash.Error.Forbidden{}} = send |> Ash.Changeset.for_update(:update, %{}, actor: owner) |> Ash.update()
      assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(send, actor: owner)
    end
  end

  test "a resource that says nothing of the framework is an app's own, and its reads get no rule" do
    own = compile(false, actions: "defaults([:read])", policies: "policy always() do\n authorize_if always()\n end")
    policies = fn {:ok, state} -> length(Spark.Dsl.Transformer.get_entities(state, [:policies])) end
    state = Function.capture(own, :spark_dsl_config, 0).()
    silent = update_in(state, [[:samen], Access.key(:opts)], &Keyword.delete(&1, :framework))
    marked = Spark.Dsl.Transformer.set_option(state, [:samen], :framework, true)
    assert policies.(Samen.Transformers.SuiteReadRights.transform(silent)) == policies.({:ok, state})
    # CONTROL
    assert policies.(Samen.Transformers.SuiteReadRights.transform(marked)) == policies.({:ok, state}) + 1
  end

  defp reveal(person, actor), do: Person |> Ash.ActionInput.for_action(:reveal_person, %{subject_id: person.id}, actor: actor) |> Ash.run_action()

  defp compile(framework?, parts) do
    body = """
    samen do
      #{parts[:samen]}
    end

    actions do
      #{parts[:actions]}
    end

    policies do
      #{parts[:policies]}
    end
    """

    MeaningFixture.compile!(body, :scratch, framework: framework?, authorizers: "[Ash.Policy.Authorizer]")
  end
end
