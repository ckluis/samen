defmodule Samen.Suite.SiblingsTest do
  @moduledoc """
  How one scope of an app finds another (`Samen.Suite.Names.roots/1`, `sibling/3` and `resolve_key/2`, ADR-058): the tasks of a CRM
  page, the record a tag goes on, the membership of a record's owner. The app may have the other scope as its own module, may have
  moved it into a suite, or may have listed the suite from the start, and the one that asks may itself be a suite.
  """
  use ExUnit.Case, async: false

  alias Samen.Suite.Names
  alias SamenCore.Support.{MovedSuites, TagsFixture, WorkFixture}

  # an app with a domain `Work` of its own and one that is no scope
  defmodule Shop.Work do
    use Ash.Domain, validate_config_inclusion?: false
    resources(do: resource(Samen.Suite.SiblingsTest.Shop.Work.Task))
  end

  defmodule Shop.Work.Task do
    use Ash.Resource, domain: Samen.Suite.SiblingsTest.Shop.Work, data_layer: Ash.DataLayer.Ets
    attributes(do: uuid_primary_key(:id))
  end

  # beside the resources, and no resource
  defmodule Shop.Work.Labels do
    def all, do: []
  end

  @work ["Work", "WorkScope"]

  describe "the namespaces a scope stands in" do
    test "an app's domain stands beside the app's others; a suite where its tables came from; a new app's suite beside none" do
      assert Names.roots(Shop.Crm) == [["Samen", "Suite", "SiblingsTest", "Shop"]]
      assert Names.roots(MovedSuites.Work) == [["Driftwood"]]
      assert Names.roots(Samen.Scopes.Work) == []
      assert Names.roots(Lonely) == []
      # two sets of one suite came from one app: one namespace
      assert Names.roots(MovedSuites.Book) == [["Driftwood"]]
    end
  end

  describe "sibling/3" do
    test "the app's own module, under either name an app gives the scope" do
      assert Names.sibling(Shop.Crm, @work, "Task") == Shop.Work.Task
      assert Names.sibling(Shop.Crm, ["Other", "Work"], "Task") == Shop.Work.Task
      assert Names.sibling(Shop.Crm, @work, "Nothing") == nil
      # a module of that name that is no resource is nobody's neighbour
      assert Names.sibling(Shop.Crm, @work, "Labels") == nil
      assert Names.sibling(Shop.Crm, ["Mailbox"], "Connection") == nil
      # the scope's resource is asked for by its name in text, never by a module
      assert_raise FunctionClauseError, fn -> apply(Names, :sibling, [Shop.Crm, @work, :Task]) end
    end

    test "the suite's resource once the app moved the scope, also when a suite asks" do
      MovedSuites.run!([MovedSuites.Work])
      assert Names.sibling(Driftwood.Crm, @work, "Task") == MovedSuites.Work.Task
      assert Names.sibling(MovedSuites.Tags, @work, "Task") == MovedSuites.Work.Task
    end

    test "in a new app the listed suite's; a suite the app does not list is not the app's" do
      assert Names.sibling(MyShop.Crm, @work, "Task") == nil
      assert Names.sibling(Samen.Scopes.Tags, @work, "Task") == nil
      MovedSuites.run!([Samen.Scopes.Work])
      assert Names.sibling(MyShop.Crm, @work, "Task") == Samen.Scopes.Work.Task
      assert Names.sibling(Samen.Scopes.Tags, @work, "Task") == Samen.Scopes.Work.Task
      # an app's own module comes first
      assert Names.sibling(Shop.Crm, @work, "Task") == Shop.Work.Task
    end

    test "a suite that is switched off is not there for its neighbours; an app's own module has no switch; CONTROL: on again it is" do
      MovedSuites.run!([Samen.Scopes.Work, Samen.Scopes.Crm])
      SamenCore.Support.SuiteSwitch.off!([:work])
      assert Names.sibling(MyShop.Crm, @work, "Task") == nil
      assert Names.sibling(Samen.Scopes.Crm, @work, "Task") == nil
      assert Names.sibling(Shop.Crm, @work, "Task") == Shop.Work.Task
      # what the app has is still found by its name: export and erasure go by it
      assert Names.resolve_key("Work", "Task") == {:ok, Samen.Scopes.Work.Task}

      SamenCore.Support.SuiteSwitch.on!()
      assert Names.sibling(MyShop.Crm, @work, "Task") == Samen.Scopes.Work.Task
    end
  end

  describe "resolve_key/2" do
    test "a domain of the app before the suite of the same name, and only what the app lists" do
      assert Names.resolve_key("Work", "Task") == :error
      MovedSuites.run!([Samen.Scopes.Work])
      assert Names.resolve_key("Work", "Task") == {:ok, Samen.Scopes.Work.Task}
      assert Names.resolve_key("Work", "Project") == {:ok, Samen.Scopes.Work.Project}

      MovedSuites.run!([Samen.Scopes.Work, Shop.Work])
      assert Names.resolve_key("Work", "Task") == {:ok, Shop.Work.Task}
      assert Names.resolve_key("Work", "Nothing#{System.unique_integer([:positive])}") == :error
    end
  end

  describe "the record a tag goes on" do
    setup do
      Samen.TestSandbox.shared!(SamenCore.TestRepo)
      :ok
    end

    test "in a new app a tag of the suite goes on a record of the app's own domain; without the domain in the list the key is unknown" do
      org = Ash.UUID.generate()
      project = WorkFixture.Project |> Ash.Changeset.for_create(:create, %{name: "Roof", org_id: org}) |> Ash.create!(authorize?: false)
      check = &Samen.Policy.SubjectInOrg.subject_in_org(Samen.Scopes.Tags.Tagging, "work_fixture.project", project.id, &1)

      assert check.(org) == {:error, :unknown_subject_key}
      MovedSuites.run!([Samen.Scopes.Tags, WorkFixture])
      assert check.(org) == :ok
      assert check.(Ash.UUID.generate()) == {:error, :not_found}
      # the app's own tags answer as before
      assert Samen.Policy.SubjectInOrg.subject_in_org(TagsFixture.Tagging, "work_fixture.project", project.id, org) == :ok
    end

    test "a key that names a suite the app does not list is unknown, whichever module asks" do
      for tagging <- [Samen.Scopes.Tags.Tagging, TagsFixture.Tagging], key <- ["work.task", "scopes.work", "identity.org"] do
        assert Samen.Policy.SubjectInOrg.subject_in_org(tagging, key, Ash.UUID.generate(), Ash.UUID.generate()) == {:error, :unknown_subject_key}
      end
    end
  end

  describe "the event ledger" do
    defp configure(value) do
      before = Application.fetch_env(:samen_core, Samen.Analytics)
      Application.put_env(:samen_core, Samen.Analytics, value)

      on_exit(fn ->
        case before do
          {:ok, old} -> Application.put_env(:samen_core, Samen.Analytics, old)
          :error -> Application.delete_env(:samen_core, Samen.Analytics)
        end
      end)
    end

    test "is the suite's where the app lists it, and the one the app names comes first" do
      configure([])
      assert Samen.Analytics.product_event_resource() == nil
      MovedSuites.run!([Samen.Scopes.Analytics])
      assert Samen.Analytics.product_event_resource() == Samen.Scopes.Analytics.ProductEvent
      configure(product_event_resource: Some.App.ProductEvent)
      assert Samen.Analytics.product_event_resource() == Some.App.ProductEvent
    end

    test "a line that names a module the app moved means the suite's" do
      configure(product_event_resource: Driftwood.Work.Task)
      assert Samen.Analytics.product_event_resource() == Driftwood.Work.Task
      MovedSuites.run!([MovedSuites.Work])
      assert Samen.Analytics.product_event_resource() == MovedSuites.Work.Task
    end
  end

  describe "names the app wrote for later" do
    test "an adopted suite and its resources keep the former name; a new app's suite, a former module and any other keep their own" do
      assert Names.stored(MovedSuites.Marketing) == Driftwood.Marketing
      assert Names.stored(MovedSuites.Marketing.Send) == Driftwood.Marketing.Send
      assert Names.stored(MovedSuites.Outreach) == Samen.WebTest.Outreach
      for same <- [Samen.Scopes.Marketing, Samen.Scopes.Marketing.Send, Driftwood.Marketing, Driftwood.Marketing.Send, Shop.Work.Task, Enum], do: assert(Names.stored(same) == same)
    end

    test "a stored domain is found as the listed suite, as an atom and as text; a name that is no such scope is not" do
      MovedSuites.run!([MovedSuites.Crm, MovedSuites.Marketing])

      for name <- [Driftwood.Marketing, "Elixir.Driftwood.Marketing", MovedSuites.Marketing, "Elixir.SamenCore.Support.MovedSuites.Marketing"],
          do: assert(Names.mounted(name, :__marketing__) == {:ok, MovedSuites.Marketing})

      for name <- [Driftwood.Marketing, MovedSuites.Marketing], do: assert(Names.mounted(name, :__outreach__) == :error)
      for name <- [MovedSuites.Crm, Enum, nil, "Elixir.No.Such.Module.#{System.unique_integer([:positive])}", 7, %{}], do: assert(Names.mounted(name, :__marketing__) == :error)
    end
  end

  describe "suites that refer to each other" do
    test "what an app has to list too, and the abbrevs of both in a statement" do
      MovedSuites.run!([MovedSuites.SalesOps])
      assert Names.missing(MovedSuites.SalesOps) == [MovedSuites.Crm]
      MovedSuites.run!([MovedSuites.Crm, MovedSuites.SalesOps])
      assert Names.missing(MovedSuites.SalesOps) == []
      assert Names.missing(MovedSuites.Crm) == []

      assert %{vendor: "dvs", lead: "dls", person: "fpr", opportunity: "fop"} = Names.prefixes(MovedSuites.SalesOps)
      # CONTROL: one that refers to no other has its own only
      assert Names.prefixes(MovedSuites.Crm) == MovedSuites.Crm.__samen_suite__().prefixes
    end
  end
end
