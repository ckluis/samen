defmodule SamenCore.WrongMovesTest do
  @moduledoc """
  The moves a developer new to the framework is likely to make, one fixture each, and the gate step that refuses it. For every
  move: the named check fails, its message says what to do, a written exception clears it, and the same code done right
  passes.

    1. an Ecto query on a tenant table (`samen.verify.read_scope --max-sanctioned-raw`)
    2. a person's data in a clear-text column (`samen.verify.pii_classify`, whatever the baseline says)
    3. a table made by hand (`samen.verify.catalog_parity`; its fixtures are in `verify_catalog_parity_test.exs`)
    4. a plain Ash resource, served or not (`samen.verify.resources`)
    5. a resource with no organisation scope, or with no policies (`samen.verify.resources`)
    6. `authorize?: false` on a read or a write (`samen.verify.read_scope`)
    7. a route with no gate (`samen.verify.routes`; pages and route macros are in `samen_web`'s `route_governance_test.exs`)
    8. an adapter that only says ok (`samen.verify.adapters`)
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Samen.Verify.ReadScope, as: ReadScopeTask
  alias Mix.Tasks.Samen.Verify.Resources, as: ResourcesTask
  alias Samen.Lint.{ModuleSource, ReadScope, RouteGovernance, StubbedAdapters}
  alias Samen.PiiClassify
  alias Samen.ResourceGovernance
  alias SamenCore.Support.PiiClassify.PersonRecord
  alias SamenCore.Support.SameOrgFkFixture

  # --- fixtures of moves 4 and 5 ------------------------------------------------------------------

  # samen_core has no JSON:API; this section is what `Samen.Scope.ApiKey.json_api_type/1` reads on a resource that does.
  defmodule JsonApi do
    @section %Spark.Dsl.Section{name: :json_api, schema: [type: [type: :string]]}
    use Spark.Dsl.Extension, sections: [@section]
  end

  defmodule Domain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(SamenCore.WrongMovesTest.Plain)
      resource(SamenCore.WrongMovesTest.Floored)
      resource(SamenCore.WrongMovesTest.ForbiddenFirst)
      resource(SamenCore.WrongMovesTest.Global)
      resource(SamenCore.WrongMovesTest.ViewerWrites)
      resource(SamenCore.WrongMovesTest.Served)
      resource(SamenCore.WrongMovesTest.ServedAndScoped)
      resource(SamenCore.WrongMovesTest.NoPolicies)
      resource(SamenCore.WrongMovesTest.Unscoped)
      resource(SamenCore.WrongMovesTest.EitherOr)
      resource(SamenCore.WrongMovesTest.ReadsOnly)
      resource(SamenCore.WrongMovesTest.OpenBypass)
      resource(SamenCore.WrongMovesTest.SometimesScoped)
      resource(SamenCore.WrongMovesTest.OwnCheck)
      resource(SamenCore.WrongMovesTest.OpenOnPurpose)
      resource(SamenCore.WrongMovesTest.OpenWithoutReason)
      resource(SamenCore.WrongMovesTest.OpenForNothing)
      resource(SamenCore.WrongMovesTest.JobOnly)
      resource(SamenCore.WrongMovesTest.Scoped)
    end
  end

  defmodule Plain do
    use Ash.Resource, domain: SamenCore.WrongMovesTest.Domain, data_layer: Ash.DataLayer.Ets

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule Unregistered do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Ets

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule InMyClinic do
    use Ash.Policy.SimpleCheck
    def describe(_), do: "the record belongs to the actor's clinic"
    def match?(_, _, _), do: true
  end

  # Each remaining fixture has an `org_id`, the authorizer, and the policies named here.
  for {name, extensions, policies} <- [
        {:Served, [JsonApi],
         quote do
           policy always() do
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:ServedAndScoped, [JsonApi],
         quote do
           policy Samen.Policy.ApiKeyScopeRefused do
             forbid_if(always())
           end

           policy always() do
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:NoPolicies, [], nil},
        {:Unscoped, [],
         quote do
           policy always() do
             authorize_if(actor_present())
           end
         end},
        {:EitherOr, [],
         quote do
           policy always() do
             authorize_if(Samen.Policy.OrgScope)
             authorize_if(actor_present())
           end
         end},
        {:ReadsOnly, [],
         quote do
           policy action_type(:read) do
             authorize_if(Samen.Policy.OrgScope)
           end

           policy action_type([:create, :destroy]) do
             authorize_if(actor_present())
           end
         end},
        {:OpenBypass, [],
         quote do
           bypass action(:read) do
             authorize_if(always())
           end

           policy always() do
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:SometimesScoped, [],
         quote do
           policy actor_attribute_equals(:role, :member) do
             authorize_if(Samen.Policy.OrgScope)
           end

           policy always() do
             authorize_if(actor_present())
           end
         end},
        {:OwnCheck, [],
         quote do
           policy always() do
             authorize_if(SamenCore.WrongMovesTest.InMyClinic)
           end
         end},
        {:OpenOnPurpose, [],
         quote do
           bypass action(:read) do
             description("open: the public page has no actor")
             authorize_if(always())
           end

           policy always() do
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:OpenWithoutReason, [],
         quote do
           policy always() do
             description("open: ")
             authorize_if(always())
           end
         end},
        {:OpenForNothing, [],
         quote do
           policy always() do
             description("open: nothing is open here")
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:JobOnly, [],
         quote do
           bypass action(:read) do
             authorize_if(AshOban.Checks.AshObanInteraction)
           end

           policy action(:read) do
             forbid_if(always())
           end

           policy action_type([:create, :destroy]) do
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:Floored, [],
         quote do
           policy action_type(:read) do
             forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
             authorize_if(Samen.Policy.OrgScope)
           end

           policy action_type([:create, :destroy]) do
             forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:ForbiddenFirst, [],
         quote do
           policy always() do
             forbid_if(always())
             authorize_if(always())
           end
         end},
        {:ViewerWrites, [],
         quote do
           policy always() do
             forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
             authorize_if(Samen.Policy.OrgScope)
           end
         end},
        {:Scoped, [],
         quote do
           policy always() do
             forbid_unless(Samen.Policy.OrgScope)
             authorize_if(actor_present())
           end

           policy action_type(:destroy) do
             forbid_if(always())
           end
         end}
      ] do
    body =
      quote do
        use Ash.Resource,
          domain: SamenCore.WrongMovesTest.Domain,
          data_layer: Ash.DataLayer.Ets,
          authorizers: [Ash.Policy.Authorizer],
          extensions: unquote(extensions)

        attributes do
          uuid_primary_key(:id)
          attribute(:org_id, :uuid, public?: true)
        end

        actions do
          defaults([:read, :destroy, create: :*])

          action :count_all, :integer do
            run(fn _, _ -> {:ok, 0} end)
          end
        end

        unquote(if extensions != [], do: quote(do: json_api(do: type("thing"))))
        unquote(if policies, do: quote(do: policies(do: unquote(policies))))
      end

    Module.create(Module.concat(__MODULE__, name), body, Macro.Env.location(__ENV__))
  end

  alias __MODULE__.{ForbiddenFirst, JobOnly, OpenForNothing, OpenOnPurpose, OpenWithoutReason}
  alias __MODULE__.{EitherOr, NoPolicies, OpenBypass, OwnCheck, ReadsOnly, Scoped, Served, ServedAndScoped}
  # A table outside every organisation, with a policy described as open.
  defmodule Global do
    use Ash.Resource, domain: SamenCore.WrongMovesTest.Domain, data_layer: Ash.DataLayer.Ets, authorizers: [Ash.Policy.Authorizer]

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end

    policies do
      policy always() do
        description("open: the list of countries")
        authorize_if(always())
      end
    end
  end

  alias __MODULE__.{Floored, SometimesScoped, Unscoped, ViewerWrites}

  defp report(resources, exceptions \\ %{}),
    do: ResourceGovernance.report(List.wrap(resources), [Domain, SameOrgFkFixture], exceptions)

  # What is wrong with a fixture besides being a plain Ash resource (every one above is).
  defp policy_findings(resource) do
    for v <- report(resource).violations, not (v =~ "is not declared with `use Samen.Resource`"), do: v
  end

  defp scratch!(source) do
    dir = Path.join(System.tmp_dir!(), "wrong_moves_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "move.ex"), source)
    dir
  end

  defp calls(source), do: ReadScope.scan_calls(source, "move.ex")
  defp summary(source), do: for(c <- calls(source).calls, do: {c.kind, c.call, c.read_line, c.status})

  # --- move 1 -------------------------------------------------------------------------------------

  @raw """
  defmodule MyApp.Reports do
    def all_invoices, do: MyApp.Repo.all(MyApp.Billing.Invoice)
  end
  """

  describe "move 1: an Ecto query on a tenant table" do
    test "fails, names the call and what to do" do
      assert %{violations: [v]} = ReadScopeTask.scan([scratch!(@raw)], 0, raw: 0)
      assert v =~ "move.ex:2 — all_invoices/0"
      assert v =~ "`MyApp.Repo.all` passes by every Ash policy"
      assert v =~ "use an Ash action with the actor"
    end

    test "a written reason clears it, up to the ceiling" do
      marked = String.replace(@raw, "  def all", "  # authz-scope: a nightly total over all organisations, no person's data\n  def all")
      # the marker must sit inside the function
      assert %{violations: [_ | _]} = ReadScopeTask.scan([scratch!(marked)], 0, raw: 1)

      marked = """
      defmodule MyApp.Reports do
        def all_invoices do
          # authz-scope: a nightly total over all organisations, no person's data
          MyApp.Repo.all(MyApp.Billing.Invoice)
        end
      end
      """

      assert %{violations: []} = ReadScopeTask.scan([scratch!(marked)], 0, raw: 1)
      assert %{violations: [over]} = ReadScopeTask.scan([scratch!(marked)], 0, raw: 0)
      assert over =~ "over the ceiling of 0 (--max-sanctioned-raw)"
    end

    test "an Ash action passes, and so does a transaction around it" do
      source = """
      defmodule MyApp.Reports do
        def all_invoices(scope) do
          MyApp.Repo.transaction(fn -> Ash.read!(MyApp.Billing.Invoice, scope: scope) end)
        end
      end
      """

      assert %{violations: []} = ReadScopeTask.scan([scratch!(source)], 0, raw: 0, writes: 0)
    end

    test "every way to name the repo is seen" do
      source = """
      defmodule MyApp.Reports do
        alias MyApp.Repo, as: DB
        @repo MyApp.Repo
        def a(q), do: DB.one(q)
        def b(repo, q), do: repo.query!(q)
        def c(q), do: repo().all(q)
        def d(q), do: @repo.delete_all(q)
        def e(sql), do: Ecto.Adapters.SQL.query!(MyApp.Repo, sql, [])
        def f(rows), do: MyApp.Repo.insert_all("inv_invoice", rows)
        def g(rows), do: Enum.map(rows, &MyApp.Repo.preload(&1, :lines))
        defp repo, do: MyApp.Repo
      end
      """

      assert Enum.map(summary(source), &elem(&1, 2)) == [4, 5, 6, 7, 8, 9, 10]
    end
  end

  # --- move 2 -------------------------------------------------------------------------------------

  describe "move 2: a person's data in a clear-text column" do
    setup do
      table = AshPostgres.DataLayer.Info.table(PersonRecord)
      cols = for a <- Ash.Resource.Info.attributes(PersonRecord), do: {table, to_string(a.source || a.name)}
      %{table: table, baseline: MapSet.new(cols)}
    end

    test "fails although a fresh schema.dict.json holds the column, and names the way out", %{baseline: baseline} do
      flags = PiiClassify.scan_resource(PersonRecord, baseline)
      names = Enum.map(flags, & &1.logical_name)
      assert :ssn in names and :dob in names

      message = flags |> Enum.find(&(&1.logical_name == :ssn)) |> PiiClassify.format_flag()
      assert message =~ "schema.dict.json, which does not clear a column with an identifier's name"
      assert message =~ "route it through the vault"
    end

    test "the baseline still covers free text", %{baseline: baseline} do
      names = PersonRecord |> PiiClassify.scan_resource(baseline) |> Enum.map(& &1.logical_name)
      refute :notes in names
      # control: without the baseline the same column is a finding
      assert :notes in (PersonRecord |> PiiClassify.scan_resource() |> Enum.map(& &1.logical_name))
    end

    test "a reviewed clearance by two people clears it, one by the same person does not", %{table: table, baseline: baseline} do
      ssn = Enum.find(Ash.Resource.Info.attributes(PersonRecord), &(&1.name == :ssn))
      entry = %Samen.NonPii.Entry{table_name: table, column_name: to_string(ssn.source || ssn.name), cleared_by: "a", reviewed_by: "b"}
      names = fn entries -> PersonRecord |> PiiClassify.scan_resource(baseline, entries) |> Enum.map(& &1.logical_name) end

      refute :ssn in names.([entry])
      assert :ssn in names.([%{entry | reviewed_by: "a"}])
    end

    test "a short token must be a word of the name; a registered blind index is not an identifier" do
      for name <- ~w(email user_email home_address ssn patient_dob cdl_expiry), do: assert(PiiClassify.identifier_name?(name), name)
      for name <- ~w(waiting_since reinstated_reason notes email_bidx), do: refute(PiiClassify.identifier_name?(name), name)
      # an unregistered one gets no exemption from its suffix
      assert PiiClassify.identifier_name?("phone_bidx")
    end
  end

  # --- move 4 -------------------------------------------------------------------------------------

  describe "move 4: a plain Ash resource" do
    test "fails: not extended, no policies" do
      assert [_no_authorizer, _no_extension] = violations = report(Plain).violations
      text = Enum.join(violations)
      assert text =~ "declare it with `use Samen.Resource`"
      assert text =~ "has no policy authorizer, so every caller may do everything"
    end

    test "fails when no domain lists it, and says so" do
      assert Enum.any?(report(Unregistered).violations, &(&1 =~ "belongs to no domain"))
      refute Enum.any?(report(Plain).violations, &(&1 =~ "domain"))
    end

    test "fails when it is served over JSON:API without the key-scope check; with the check it passes that rule" do
      assert [v] = policy_findings(Served)
      assert v =~ "a key's scopes do not bound it"
      assert policy_findings(ServedAndScoped) == []
    end

    test "the framework's own kind of resource passes" do
      assert %{violations: [], checked: 1} = report(SameOrgFkFixture.Parent)
    end
  end

  # --- move 5 -------------------------------------------------------------------------------------

  describe "move 5: no organisation scope, or no policies" do
    test "a Samen resource whose policies never name the organisation fails, and the message gives the policy to add" do
      assert [v] = report(SameOrgFkFixture.NotOrgScoped).violations
      assert v =~ "NotOrgScoped"
      assert v =~ "authorize_if Samen.Policy.OrgScope" or v =~ "has no policy authorizer"
    end

    test "each way to miss it fails, and names the actions left open" do
      assert [v] = policy_findings(NoPolicies)
      assert v =~ "has the policy authorizer but no policy"

      for {resource, open} <- [
            {Unscoped, ":read, :destroy, :create"},
            {EitherOr, ":read, :destroy, :create"},
            {ReadsOnly, ":destroy, :create"},
            {OpenBypass, ":read"},
            {SometimesScoped, ":read, :destroy, :create"},
            {OpenWithoutReason, ":read, :destroy, :create"}
          ] do
        assert [v] = policy_findings(resource)
        assert v =~ "no tenant policy always narrows", inspect(resource)
        actions = Regex.scan(~r/:(\w+)/, v |> String.split("always narrows ") |> List.last() |> String.split(" — ") |> hd())
        assert Enum.sort(Enum.map(actions, &hd/1)) == open |> String.split(", ") |> Enum.sort(), inspect(resource)
      end
    end

    test "a scoped resource passes: the tenant check decides first, and an action nobody may run is narrowed" do
      assert policy_findings(Scoped) == []
    end

    test "a refusal of everybody that comes first decides, whatever the policy says after it" do
      assert policy_findings(ForbiddenFirst) == []
    end

    test "a table outside every organisation opens nothing, so its description is no exception to report" do
      assert %{open: []} = report(Global)
      assert policy_findings(Global) == []
      # CONTROL
      assert [_] = report(OpenOnPurpose).open
    end

    test "an action only the job runner may run is narrowed, and a generic action is not judged" do
      assert policy_findings(JobOnly) == []
    end

    test "an action open on purpose passes with the reason its policy gives, and the gate reports it" do
      assert policy_findings(OpenOnPurpose) == []
      assert report(OpenOnPurpose).open == [{OpenOnPurpose, [:read], "the public page has no actor"}]
      assert report(OpenWithoutReason).open == []
    end

    test "a policy described as open that opens nothing fails" do
      assert [v] = policy_findings(OpenForNothing)
      assert v =~ "opens no action"
    end

    test "the app's approvals table counts as registered, whatever domain holds it" do
      refute Enum.any?(ResourceGovernance.problems(Plain, MapSet.new([Plain])), &(&1 =~ "ash_domains"))
      was = Application.get_env(:samen_core, Samen.Approvals)
      on_exit(fn -> if was, do: Application.put_env(:samen_core, Samen.Approvals, was), else: Application.delete_env(:samen_core, Samen.Approvals) end)
      unlisted = fn -> Enum.any?(ResourceGovernance.report([Plain], []).violations, &(&1 =~ "is not listed by a domain")) end
      assert unlisted.()
      Application.put_env(:samen_core, Samen.Approvals, approval_resource: Plain)
      refute unlisted.()
    end

    test "an app's own tenant check counts once the app names it" do
      assert [_] = policy_findings(OwnCheck)
      Application.put_env(:samen_core, :tenant_policy_checks, [InMyClinic])
      on_exit(fn -> Application.delete_env(:samen_core, :tenant_policy_checks) end)
      assert policy_findings(OwnCheck) == []
    end
  end

  describe "exceptions of moves 4 and 5" do
    test "a written reason clears the resource and is reported" do
      assert %{violations: [], exceptions: [{Plain, "one job reads it"}]} = report(Plain, %{Plain => "one job reads it"})
    end

    test "an empty reason, a module that is no resource, and a resource without a problem each fail" do
      assert Enum.any?(report(Plain, %{Plain => " "}).violations, &(&1 =~ "without a reason"))
      assert [v] = report(SameOrgFkFixture.Parent, %{Gone => "why"}).violations
      assert v =~ "is no resource of this app"
      assert [v] = report(SameOrgFkFixture.Parent, %{SameOrgFkFixture.Parent => "why"}).violations
      assert v =~ "has no problem any more"
    end

    test "an action that needs no role is named with the role to ask for; CONTROL: a resource that asks for it has none" do
      assert [write, read] = ResourceGovernance.role_problems(OwnCheck)
      assert write =~ ~r/lower role than member may run :(create, :destroy|destroy, :create) /
      assert write =~ "forbid_unless {Samen.Policy.RoleAtLeast, role: :member}"
      assert write =~ "open_writes("
      assert read =~ "a lower role than viewer may run :read "
      assert read =~ "open_reads(read:"

      assert [only_writes] = ResourceGovernance.role_problems(ViewerWrites)
      assert only_writes =~ "a lower role than member may run"
      assert ResourceGovernance.role_problems(Floored) == []
    end

    test "an action nobody may run, one open with a reason, and a resource without an organisation or policies are not asked for a role" do
      assert [write] = ResourceGovernance.role_problems(JobOnly)
      refute write =~ ":read"
      assert [write] = ResourceGovernance.role_problems(OpenOnPurpose)
      refute write =~ ":read"
      assert ResourceGovernance.role_problems(Plain) == []
    end

    test "an action that reveals a protected field asks for a member; a generic action that reveals none is not judged" do
      found = ResourceGovernance.role_problems(SamenCore.Support.RevealDomain.RevealPerson)
      assert Enum.any?(found, &(&1 =~ "lower role than member" and &1 =~ ":reveal_email"))
      refute Enum.any?(ResourceGovernance.role_problems(OwnCheck), &(&1 =~ ":count_all"))
    end

    test "a generic action that reveals nothing is not named, however low its floor" do
      assert {:count_all, :action, :any} in Samen.Policy.Rights.table(OwnCheck)
      assert ResourceGovernance.role_problems(OwnCheck) != []
      refute Enum.any?(ResourceGovernance.role_problems(OwnCheck), &(&1 =~ "count_all"))
    end

    test "the findings about roles are printed, and fail with --role-floors" do
      assert [found | _] = found_all = ResourcesTask.role_findings([OwnCheck, Floored])
      assert found =~ "WrongMovesTest.OwnCheck: a lower role than member"
      assert length(found_all) == 2
      assert ResourcesTask.judged(found_all, []) == {[], found_all}
      assert ResourcesTask.judged(found_all, role_floors: true) == {found_all, []}
    end

    test "the task finds the resources among an app's modules, and says so when a module does not load" do
      assert {[Plain], []} = ResourcesTask.resources_of([Plain, Domain, String])
      assert {[], [v]} = ResourcesTask.resources_of([No.Such.Module])
      assert v =~ "could not be loaded"
      assert ModuleSource.fixture?(Plain)
      refute ModuleSource.fixture?(ResourceGovernance)
      refute ModuleSource.fixture?(No.Such.Module)
    end
  end

  # --- move 6 -------------------------------------------------------------------------------------

  describe "move 6: authorize?: false" do
    test "a read fails when the option sits on the query it is built from" do
      source = """
      defmodule MyApp.Reports do
        def piped(r), do: r |> Ash.Query.for_read(:read, %{}, authorize?: false) |> Ash.read!()

        def through_a_variable(r) do
          q = Ash.Query.for_read(r, :read, %{}, authorize?: false)
          q |> Ash.read!()
        end

        def scoped(r, scope), do: r |> Ash.Query.for_read(:read, %{}, scope: scope) |> Ash.read!()
      end
      """

      assert {violations, 2, 0} = ReadScope.scan_source(source, "move.ex")
      assert Enum.map(violations, & &1.fun) == [:piped, :through_a_variable]
      assert %{violations: v} = ReadScopeTask.scan([scratch!(source)], 0)
      assert length(v) == 2
      assert ReadScope.remedy() =~ "Pin it with an explicit `org_id`/`id` filter"
    end

    @write """
    defmodule MyApp.Import do
      def run(attrs), do: Ash.create!(MyApp.Crm.Contact, attrs, authorize?: false)
      def piped(cs), do: cs |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.update!()
      def fine(attrs, scope), do: Ash.create!(MyApp.Crm.Contact, attrs, scope: scope)
    end
    """

    test "a write fails, on the call and on the changeset stage" do
      assert %{violations: [a, b]} = ReadScopeTask.scan([scratch!(@write)], 0, writes: 0)
      assert a =~ "move.ex:2 — run/1: `create!` with `authorize?: false` writes without the tenant policy"
      assert a =~ "pass the actor"
      assert b =~ "move.ex:3 — piped/1"
    end

    test "a file marker clears the file's writes, and each still counts toward the ceiling" do
      dir = scratch!("# authz-scope-file: sample rows, before any user exists\n" <> @write)
      assert %{violations: []} = ReadScopeTask.scan([dir], 0, writes: 2)
      assert %{violations: [over]} = ReadScopeTask.scan([dir], 0, writes: 1)
      assert over =~ "2 write(s) with authorize?: false carry a written reason, over the ceiling of 1"
    end

    test "a file marker never covers a read" do
      source = """
      # authz-scope-file: sample rows
      defmodule MyApp.Seeds do
        def run(r), do: Ash.create!(r, %{}, authorize?: false)
        def all(r), do: Ash.read!(r, authorize?: false)
      end
      """

      assert %{violations: [v]} = ReadScopeTask.scan([scratch!(source)], 0, writes: 1, raw: 0)
      assert v =~ "move.ex:4 — all/1"
    end

    test "a marker written for a write does not reach the read under it" do
      source = """
      defmodule MyApp.Import do
        def run(r) do
          # authz-scope: the import runs before any user exists
          Ash.create!(r, %{}, authorize?: false)
          Ash.read!(r, authorize?: false)
        end
      end
      """

      assert {[%{read_line: 5}], 1, 0} = ReadScope.scan_source(source, "move.ex")
      assert [{:write, "create!", 4, :marked}] = summary(source)
    end

    test "a marker that covers no call fails; one named in a doc or above a load does not" do
      stale = """
      # authz-scope-file: nothing here writes any more
      defmodule MyApp.Import do
        def run(r) do
          # authz-scope: the call below was removed
          r
        end
      end
      """

      assert %{violations: [a, b]} = ReadScopeTask.scan([scratch!(stale)], 0, writes: 0)
      assert a =~ "move.ex:1: this authz-scope marker covers no call any more"
      assert b =~ "move.ex:4"

      kept = """
      defmodule MyApp.Import do
        @moduledoc "Write `# authz-scope: why` above such a call."
        def run(r) do
          # authz-scope: the key's own membership, before any actor exists
          Ash.load(r, [:membership], authorize?: false)
        end
      end
      """

      assert %{violations: []} = ReadScopeTask.scan([scratch!(kept)], 0, writes: 0, raw: 0)
    end

    test "without its ceiling a check is not judged, and the task's reads are" do
      assert %{violations: [], direct_calls: [_, _]} = ReadScopeTask.scan([scratch!(@write)], 0)
    end
  end

  # --- move 7 -------------------------------------------------------------------------------------

  defmodule RequirePartner do
    def init(opts), do: opts
    def call(conn, _opts), do: conn
  end

  defmodule Pages do
    def init(action), do: action
    def call(conn, _action), do: conn
  end

  defmodule Router do
    use Phoenix.Router, helpers: false
    alias SamenCore.WrongMovesTest.RequirePartner

    pipeline :partner do
      plug(RequirePartner)
    end

    get("/healthz", SamenCore.WrongMovesTest.Pages, :healthz)
    get("/export/:id", SamenCore.WrongMovesTest.Pages, :export)
    forward("/api", SamenCore.WrongMovesTest.Pages)

    scope "/partner" do
      pipe_through(:partner)
      get("/orders/:id", SamenCore.WrongMovesTest.Pages, :orders)
      get("/files/*path", SamenCore.WrongMovesTest.Pages, :files)
    end
  end

  describe "move 7: a route with no gate" do
    @public %{"GET /healthz" => "the load balancer asks it", "* /api" => "the API checks the key itself"}

    setup do
      Application.put_env(:samen_core, :route_gates, [RequirePartner])
      on_exit(fn -> Application.delete_env(:samen_core, :route_gates) end)
    end

    test "fails, names the route, its target and the way out; a written reason clears the public ones" do
      assert RouteGovernance.routers([Router, Pages]) == [Router]
      assert %{checked: 5, violations: [v], exceptions: [_, _]} = RouteGovernance.report([Router], @public)
      assert v =~ "GET /export/:id (SamenCore.WrongMovesTest.Pages :export, SamenCore.WrongMovesTest.Router) is open to anybody"
      assert v =~ "samen_*_routes"
      assert v =~ ~s(config :samen_core, :public_routes, %{"GET /export/:id" => "why"})
    end

    test "a pipeline counts only when it holds a gate" do
      Application.put_env(:samen_core, :route_gates, [])
      assert Enum.count(RouteGovernance.report([Router], @public).violations) == 3
    end

    test "an entry without a reason, for no route, or for a route with a gate fails" do
      public = Map.merge(@public, %{"GET /export/:id" => " ", "GET /gone" => "why", "GET /partner/orders/:id" => "why"})
      assert [blank, gone, gated] = RouteGovernance.report([Router], public).violations
      assert blank =~ "without a reason"
      assert gone =~ "is no route of this app"
      assert gated =~ "that route has a gate"
    end
  end

  # --- move 8 -------------------------------------------------------------------------------------

  defmodule StubStore do
    @behaviour Samen.Files.Storage
    def configured?(_config), do: true

    def put(_key, _binary, config) do
      _ = config
      {:ok, %{size: 0, provider: "s3"}}
    end

    def get(_key, _config), do: {:error, :not_implemented}
    def delete(_key, _config), do: :ok
    def presign_get(key, _config), do: {:ok, "https://files.example/" <> key}
    # No callback: a helper may answer what it likes.
    def warm_up(_config), do: :ok
  end

  defmodule ExplainedStore do
    @behaviour Samen.Files.Storage
    def configured?(_config), do: true
    def put(_key, _binary, _config), do: {:error, :not_implemented}
    # adapter-ok: this store keeps nothing, so there is nothing to delete
    def delete(_key, _config), do: :ok
    # adapter-ok: this one does work, so the comment is stale
    def get(key, _config), do: File.read(key)
    def presign_get(_key, _config), do: {:error, :not_implemented}
  end

  defmodule Handler do
    @behaviour Samen.Approvals.Handler
    def on_approve(_approval, _ctx), do: {:ok, %{}}
    def on_reject(_approval, _ctx), do: :ok
  end

  describe "move 8: an adapter that only says ok" do
    test "each callback with a literal ok fails, and the message gives the honest answer" do
      assert %{checked: 1, violations: [put, delete], exceptions: []} = StubbedAdapters.report([StubStore, Plain])
      assert put =~ "wrong_moves_test.exs:"
      assert put =~ "SamenCore.WrongMovesTest.StubStore.put/3 answers a literal ok"
      assert put =~ "{:error, :not_implemented}"
      assert delete =~ "StubStore.delete/2"
    end

    test "a written reason clears the clause and is reported; one above a clause that works fails" do
      assert %{violations: [stale], exceptions: [why]} = StubbedAdapters.report([ExplainedStore])
      assert why =~ "ExplainedStore.delete/2: this store keeps nothing"
      assert stale =~ "stands above no callback that answers a literal ok"
    end

    test "a callback whose ok means nothing to do is not judged, the work beside it is" do
      assert %{violations: [v]} = StubbedAdapters.report([Handler])
      assert v =~ "Handler.on_approve/2"
    end

    test "an adapter whose source cannot be read fails" do
      {:module, module, _, _} =
        Module.create(SamenCore.WrongMovesTest.Generated, quote do
          @behaviour Samen.WideEvent.Sink
          def handle_event(_, _), do: :ok
          def name, do: :generated
        end, file: "/nowhere/generated.ex", line: 1)

      assert [v] = StubbedAdapters.report([module]).violations
      assert v =~ "could not be read"
    end

    test "the framework's own file stores, which do their work or refuse, pass" do
      assert %{checked: 2, violations: []} = StubbedAdapters.report([Samen.Files.Storage.S3, Samen.Files.Storage.Local])
    end
  end
end
