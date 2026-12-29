defmodule Samen.SuitesTest do
  @moduledoc "Which suites an app uses (`Samen.Suites`, ADR-059): the ids, the line in the config, what stops the start, and the policy behind it."
  use ExUnit.Case, async: false

  defmodule Order do
    @moduledoc "A resource of an app that refers to a suite."
    use Ash.Resource, domain: Samen.SuitesTest.Shop

    attributes do
      uuid_primary_key(:id)
    end

    relationships do
      belongs_to(:plan, Samen.Scopes.Billing.Plan, domain: Samen.Scopes.Billing)
    end
  end

  defmodule Shop do
    @moduledoc "The domain of such an app."
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(Samen.SuitesTest.Order)
    end
  end

  import SamenCore.Support.SuiteSwitch, only: [off!: 1, on!: 0]

  alias Samen.Policy.Rights
  alias Samen.Scopes
  alias Samen.Suites
  alias SamenCore.Support.{AutomationFixture, CrmScopeFixture, OutreachFixture, SuiteSwitch}

  @root Path.expand("../../..", __DIR__)
  @operator "0f000000-0000-4000-8000-0000000000aa"

  setup do
    before = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
  end

  defp listed!(domains), do: Application.put_env(:samen_core, :host_domains, domains)

  defp refusal(fun) do
    fun.()
    nil
  rescue
    e in Suites.Refused -> e.message
  end

  defp refused(config) do
    SuiteSwitch.put(config)
    refusal(&Suites.boot_check!/0)
  end

  describe "the ids" do
    test "are these, and never change: apps store them" do
      assert Suites.ids() ==
               ~w(billing support work calendar docs tags locations analytics views crm sales_ops marketing outreach mailbox automation chat cms)a

      assert Suites.always_on() == ~w(identity primitives approvals)a
    end

    test "name every scope the framework has, and nothing else" do
      files = Path.wildcard("#{@root}/samen_core/lib/samen/scopes/*.ex") ++ Path.wildcard("#{@root}/samen_web/lib/samen/scopes/*.ex")
      assert length(files) == 20
      assert files |> Enum.map(&Path.basename(&1, ".ex")) |> Enum.sort() == Enum.sort(Enum.map(Suites.ids() ++ Suites.always_on(), &to_string/1))

      for %{id: id, module: module} <- Suites.status(), id != :chat, do: assert(Code.ensure_loaded?(module), "#{id}: there is no #{inspect(module)}")
    end

    test "are found from a domain and from a resource; an app's own module has none" do
      assert Suites.id_of(Scopes.Billing) == :billing
      assert Suites.id_of(Scopes.Billing.Customer) == :billing
      assert Suites.id_of(Scopes.Identity.Org) == :identity
      assert Suites.id_of(CrmScopeFixture) == nil
      assert Suites.id_of(CrmScopeFixture.Person) == nil
      assert Suites.id_of(String) == nil
    end
  end

  describe "the config" do
    test "without a line everything is on" do
      assert Suites.off() == []
      for id <- Suites.ids() ++ Suites.always_on(), do: assert(Suites.on?(id))
    end

    test "switches off by id, by domain and by resource; what belongs to no suite stays on" do
      off!([:chat, :billing])
      assert Suites.off() == [:billing, :chat]
      for what <- [:billing, Scopes.Billing, Scopes.Billing.Invoice, :chat], do: refute(Suites.on?(what))
      for what <- [:crm, :identity, Scopes.Identity.User, CrmScopeFixture.Person], do: assert(Suites.on?(what))

      # another value is read anew
      off!([:crm])
      assert Suites.on?(:billing) and not Suites.on?(:crm)
      on!()
      assert Suites.on?(:crm)
    end

    test "RED: with every suite off one resource stays on, the feedback to whoever runs the app; CONTROL: all are on without the line" do
      resources = for %{module: suite, always_on: false} <- Suites.status(), Code.ensure_loaded?(suite), function_exported?(suite, :__samen_suite__, 0), resource <- Ash.Domain.Info.resources(suite), do: resource
      assert length(resources) > 60
      assert Enum.all?(resources, &Suites.on?/1)

      off!([:support])
      support = Ash.Domain.Info.resources(Scopes.Support)
      assert length(support) >= 10
      assert Enum.filter(support, &Suites.on?/1) == [Scopes.Support.Feedback]
      refute Suites.on?(:support) or Suites.on?(Scopes.Support)

      off!(Suites.ids())
      assert Enum.filter(resources, &Suites.on?/1) == [Scopes.Support.Feedback]
    end

    test "a domain that is off is still the app's: only what is shown loses it" do
      listed!([Scopes.Billing, Scopes.Identity, CrmScopeFixture])
      off!([:billing])
      assert Suites.on_domains() == [Scopes.Identity, CrmScopeFixture]
      assert Samen.HostDomains.registry() == [Scopes.Billing, Scopes.Identity, CrmScopeFixture]
      assert %{present: true, on: false, always_on: false} = Enum.find(Suites.status(), &(&1.id == :billing))
      assert %{present: false, on: false} = Enum.find(Suites.status(), &(&1.id == :chat))
      assert %{present: true, on: true, always_on: true} = Enum.find(Suites.status(), &(&1.id == :identity))
    end
  end

  describe "the start is refused" do
    test "for a suite that is always on, one that does not exist, and a value that is no list" do
      assert refused(off: [:identity]) =~ ":identity is always on"
      assert refused(off: [:biling]) =~ "there is no suite :biling (:billing?)"
      assert refused(off: [:zebra]) =~ ~r/there is no suite :zebra\. The suites that can be off: :billing, /
      for wrong <- [[off: :billing], [off: ["billing"]], [on: [:billing]], :billing, [:billing]], do: assert(refused(wrong) =~ "takes `off:` with a list")
      # CONTROL
      assert refused(off: [:billing, :chat]) == nil
      assert refused(off: []) == nil
    end

    test "a name is suggested when it is near enough: more than three quarters alike" do
      assert String.jaro_distance("calendar", "ae") == 0.75
      assert refused(off: [:ae]) =~ "there is no suite :ae. The suites"
      assert refused(off: [:calender]) =~ "there is no suite :calender (:calendar?)"
    end

    test "a wrong line never reads as on" do
      SuiteSwitch.put(off: [:biling])
      assert_raise Suites.Refused, fn -> Suites.on?(:billing) end
      assert_raise Suites.Refused, fn -> Suites.on?(Scopes.Billing.Customer) end
    end

    test "for a suite that another one needs, with the line to change; not when both are off or the other is not there" do
      listed!([OutreachFixture])
      assert refused(off: [:crm]) =~ ":outreach is on and needs :crm, which is off. Add :outreach to `off:`, or remove :crm."
      assert refused(off: [:crm, :outreach]) == nil
      assert refused(off: [:outreach]) == nil
      listed!([])
      assert refused(off: [:crm]) == nil
    end

    test "for a suite the app still mounts in a module of its own" do
      listed!([CrmScopeFixture])
      assert refused(off: [:crm]) =~ ":crm is off, and SamenCore.Support.CrmScopeFixture is this app's own mount of it"
      assert refused(off: [:billing]) == nil
    end

    test "by the start of the app and by the building of the schedules" do
      listed!([OutreachFixture])
      off!([:crm])
      assert refusal(fn -> Samen.Jobs.install_defaults(plugins: false) end) =~ ":outreach is on"
      {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)
      Process.unlink(supervisor)
      assert refusal(fn -> Samen.Schema.Status.checked({:ok, supervisor}, SamenCore.TestRepo) end) =~ ":outreach is on"
      refute Process.alive?(supervisor)
    end
  end

  test "each suite's mark is a resource of its blueprint and of no other: own mounts are found by it" do
    for {id, marks} <- [crm: [Opportunity], sales_ops: [Lead], work: [Task], support: [Ticket], automation: [Workflow], cms: [Page]], mark <- marks do
      source = File.read!("#{@root}/samen_core/lib/samen/scopes/#{id}.ex")
      assert source =~ inspect(mark)
    end

    # every fixture mount of samen_core whose scope can be off is recognised as that scope, once
    found =
      for id <- Suites.ids(), {:ok, modules} = :application.get_key(:samen_core, :modules), domain <- modules,
          Spark.Dsl.is?(domain, Ash.Domain), Suites.id_of(domain) == nil, not function_exported?(domain, :__samen_suite__, 0) do
        listed!([domain])
        if refused(off: [id]), do: {id, domain}
      end

    assert {:crm, CrmScopeFixture} in found
    domains = for {_id, domain} <- found, do: domain
    assert length(domains) > 5
    # one fixture mounts two scopes in one domain, as an operator's domain did; every other is one scope's
    assert Enum.sort(domains -- Enum.uniq(domains)) == [PawChart.Operator]
    assert Enum.sort(for {id, PawChart.Operator} <- found, do: id) == [:billing, :support]
  end

  test "the operator organisation goes on with Billing and with Support, and with no other suite" do
    assert Enum.filter(Suites.ids(), &Suites.operator_side?/1) == [:billing, :support]
    refute Suites.operator_side?(:identity)
  end

  describe "the needs" do
    test "are the scopes that one scope's mount asks another for" do
      assert for(id <- Suites.ids(), Suites.needs(id) != [], do: {id, Suites.needs(id)}) == [sales_ops: [:crm], outreach: [:crm]]
      assert %{needed_by: [:sales_ops, :outreach]} = Enum.find(Suites.status(), &(&1.id == :crm))
    end

    test "are what the suites themselves say: the suites they link to, and those their references lead into" do
      suites = for state <- Suites.status(), Code.ensure_loaded?(state.module), function_exported?(state.module, :__samen_suite__, 0), do: state
      assert length(suites) > 14

      for %{id: id, module: suite, always_on: false} <- suites do
        linked = for other <- suite.__samen_suite__().linked, do: Suites.id_of(other)
        assert Enum.sort(linked) == Enum.sort(Suites.needs(id)), "#{inspect(suite)} says `linked:` #{inspect(linked)}, and `needs:` is #{inspect(Suites.needs(id))}"

        blueprint = Module.concat(suite, Blueprint)
        links = if Code.ensure_loaded?(blueprint) and function_exported?(blueprint, :links, 0), do: blueprint.links(), else: []
        named = for {_role, roles} <- links, {other, _role} <- List.wrap(roles), uniq: true, do: other
        assert named -- linked == [], "#{inspect(blueprint)}.links/0 names #{inspect(named)}"

        led = for resource <- Ash.Domain.Info.resources(suite), one <- Ash.Resource.Info.relationships(resource), other = Suites.id_of(one.destination), other not in [id | Suites.always_on()], uniq: true, do: other
        assert led -- linked == [], "a reference of #{inspect(suite)} leads into #{inspect(led)}"
      end

      # CONTROL: the comparison has something to compare
      assert Scopes.SalesOps.Blueprint.links()[:lead] |> List.wrap() |> Keyword.keys() |> Enum.uniq() == [:crm]
    end
  end

  describe "the policy" do
    setup do
      before = Application.get_env(:samen_core, :operator_org_id)
      Application.put_env(:samen_core, :operator_org_id, @operator)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, :operator_org_id, before), else: Application.delete_env(:samen_core, :operator_org_id) end)
      {:ok, org: Ash.UUID.generate()}
    end

    defp actor(org, role \\ :owner, plane \\ :tenant), do: %{id: Ash.UUID.generate(), org_id: org, role: role, kind: plane, plane: plane}
    defp can?(resource, action, actor), do: Ash.can?({resource, action}, actor, run_queries?: false, maybe_is: true)

    test "is on every resource of the framework, ahead of all but the policy of the API key, whatever suite it is in" do
      resources = for resource <- Rights.mounted([:samen_core]), Samen.Info.framework?(resource), do: resource
      assert length(resources) > 60

      for resource <- resources do
        [first | _] = for policy <- Ash.Policy.Info.policies(Ash.Resource.Info.domain(resource), resource), do: policy.condition |> List.wrap() |> Enum.map(&elem(&1, 0))
        conditions = for policy <- Ash.Policy.Info.policies(Ash.Resource.Info.domain(resource), resource), do: policy.condition |> List.wrap() |> Enum.map(&elem(&1, 0))
        ahead = Enum.take_while(conditions, &(&1 != [Samen.Policy.SuiteOff]))
        assert length(ahead) < length(conditions), "#{inspect(resource)} has no policy for its suite"
        assert ahead in [[], [first]] and (ahead == [] or first == [Samen.Policy.ApiKeyScopeRefused]), "#{inspect(resource)}: #{inspect(ahead)} comes first"
      end
    end

    test "RED: while Billing is off nobody of an organisation reads or writes it, whatever the role; CONTROL: on, and another suite", %{org: org} do
      calls = fn -> for resource <- [Scopes.Billing.Customer, Scopes.Billing.Plan], action <- [:read, :create], do: can?(resource, action, actor(org)) end
      assert calls.() == [true, true, true, true]
      off!([:billing])
      assert calls.() == [false, false, false, false]
      assert can?(Scopes.Identity.Org, :read, actor(org))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Scopes.Billing.Customer, actor: actor(org))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Scopes.Billing.Customer, actor: nil)
    end

    test "the operator organisation goes on with Billing; an operator inside a tenant does not, nor anybody without the setting", %{org: org} do
      off!([:billing])
      assert can?(Scopes.Billing.Customer, :read, actor(@operator, :member))
      refute can?(Scopes.Billing.Customer, :read, actor(org, :member, :operator))
      refute can?(Scopes.Billing.Customer, :read, %{id: "x", role: :owner})

      Application.delete_env(:samen_core, :operator_org_id)
      refute can?(Scopes.Billing.Customer, :read, actor(@operator, :member))
      refute can?(Scopes.Billing.Customer, :read, actor(nil, :member))
    end

    test "code that asks without Ash's authorization takes nobody without an organisation for the operator organisation" do
      off!([:billing])
      assert Suites.on_for?(:billing, %{org_id: @operator}, SamenCore.TestRepo)
      for who <- [nil, %{}, %{org_id: nil}], do: refute(Suites.on_for?(:billing, who, SamenCore.TestRepo))
    end

    test "a suite without an operator's side is off for the operator organisation too, a bypass does not skip it", %{org: org} do
      off!([:automation])
      for who <- [org, @operator], action <- [:read, :create], do: refute(can?(AutomationFixture.Workflow, action, actor(who)))
      # its scan passes a bypass of the resource; the policy stands ahead of it
      refute can?(AutomationFixture.Reminder, :due_scan, nil)
      on!()
      assert can?(AutomationFixture.Workflow, :read, actor(org))
    end

    test "each suite closes its own resources and no other's; CONTROL: on, a person of the organisation gets in", %{org: org} do
      suites = for %{id: id, module: suite, always_on: false} <- Suites.status(), Code.ensure_loaded?(suite), function_exported?(suite, :__samen_suite__, 0), do: {id, suite}
      # feedback to whoever runs the app is the one resource its suite does not close; the test of the config above names it
      readable = fn suite -> for resource <- Ash.Domain.Info.resources(suite) -- [Scopes.Support.Feedback], do: can?(resource, :read, actor(org)) end
      assert Enum.all?(suites, fn {_id, suite} -> true in readable.(suite) end)

      for {id, suite} <- suites do
        off!([id])
        assert readable.(suite) |> Enum.uniq() == [false], "#{inspect(suite)} is off and answers"
        for {other, module} <- suites, other != id, do: assert(true in readable.(module), "#{inspect(module)} is closed while #{inspect(suite)} is off")
      end
    end

    test "what no person sees of it: the roles a resource asks for are the same" do
      assert Rights.floor(Scopes.Billing.Customer, Ash.Resource.Info.action(Scopes.Billing.Customer, :read)) == :viewer
      off!([:billing])
      assert Rights.floor(Scopes.Billing.Customer, Ash.Resource.Info.action(Scopes.Billing.Customer, :read)) == :viewer
    end
  end

  test "the app's own resources that lead into a suite that is off are named with the relationship, at the start too" do
    listed!([__MODULE__.Shop, Scopes.Billing])
    assert Suites.linked() == []
    assert Suites.linked([:billing]) == [{__MODULE__.Order, :plan, :billing}]
    off!([:chat])
    assert Suites.linked() == []
    off!([:billing])
    assert Suites.linked() == [{__MODULE__.Order, :plan, :billing}]
    # it is said, not refused
    assert refusal(&Suites.boot_check!/0) == nil
  end
end
