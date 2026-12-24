defmodule Samen.Catalog.SynonymsTest do
  @moduledoc """
  The app's own names win over the framework's words (`Samen.Catalog.Synonyms`): in the verifier and in the dictionary. The API help
  reads the same function; `Demo.ApiHelpSynonymsTest` holds it there.
  """
  use ExUnit.Case, async: false

  alias Samen.AI.Catalog
  alias Samen.Catalog.Synonyms
  alias Samen.CatalogMeaning
  alias SamenCore.Support.MeaningFixture

  @invoice """
  resource do
    description "What a customer is asked to pay."
  end

  meaning do
    label "Invoice"
    synonyms ["Bill", "claim"]
    field :total, synonyms: ["bill", "sum due"]
  end

  attributes do
    attribute :total, :integer, public?: true, description: "How much money the customer owes."
  end
  """

  # a table of its own that goes by `word` in one of the four ways
  defp other(meaning), do: ~s(resource do\n description "Money somebody wants from us."\nend\nmeaning do\n#{meaning}\nend\n)

  defp pair(meaning, opts \\ []) do
    invoice = MeaningFixture.compile!(@invoice, :full, framework: Keyword.get(opts, :invoice_framework, true))
    app = MeaningFixture.compile!(other(meaning), :scratch, framework: Keyword.get(opts, :other_framework, false))

    on_exit(fn ->
      MeaningFixture.purge(invoice)
      MeaningFixture.purge(app)
    end)

    {invoice, app}
  end

  defp clashes(resources) do
    {tables, []} = CatalogMeaning.introspect(resources)
    tables |> CatalogMeaning.check([], nil) |> Enum.filter(&(&1 =~ "names another table"))
  end

  defp entry(resources, name), do: Enum.find(Catalog.dict(resources)["tables"], &(&1["table_name"] == name))
  defp total(table), do: Enum.find(table["fields"], &(&1["logical_name"] == "total"))

  test "a framework word that names a table of the app is left out of the framework table and its field; the other words stay" do
    for meaning <- [~s(label "Bill"), ~s(synonyms ["bill"])] do
      {invoice, app} = pair(meaning)
      assert clashes([invoice, app]) == []

      table = entry([invoice, app], "piv_thing")
      assert table["synonyms"] == ["claim"]
      assert total(table)["synonyms"] == ["sum due"]
    end

    # CONTROL: without the app's table every word is offered, in the order it was written
    {invoice, app} = pair(~s(label "Demand"))
    table = entry([invoice, app], "piv_thing")
    assert table["synonyms"] == ["Bill", "claim"]
    assert total(table)["synonyms"] == ["bill", "sum due"]
  end

  test "the module's name and the table's name count as names of the app's table" do
    {_invoice, app} = pair(~s(label "Bill"))
    names = Synonyms.app_names([app])
    assert Enum.sort(names) == ["bill", "piu thing", "unclassified non pii"]

    {invoice, _app} = pair(~s(label "Bill"))
    assert Synonyms.offered(invoice, ["Piu_Thing", "unclassified non pii", " BILL ", "claim"], names) == ["claim"]
  end

  test "RED: a synonym the app wrote itself stays a violation; CONTROL: the same word from the framework gives way" do
    {invoice, app} = pair(~s(label "Bill"), invoice_framework: false)
    assert Synonyms.offered(invoice, ["bill"], Synonyms.app_names([invoice, app])) == ["bill"]
    assert [_, _] = clashes([invoice, app])

    # an app word that is the framework's label or synonym is the app's to change
    {invoice, app} = pair(~s(synonyms ["invoice"]))
    assert [clash] = clashes([invoice, app])
    assert clash =~ ~s(piu_thing: synonym "invoice")

    {invoice, app} = pair(~s(label "Bill"))
    assert clashes([invoice, app]) == []
  end

  test "RED: a clash between two tables of the framework stays a violation, and nothing is left out" do
    {invoice, other} = pair(~s(label "Bill"), other_framework: true)
    assert Synonyms.app_names([invoice, other]) == MapSet.new()
    assert [_, _] = clashes([invoice, other])
    assert entry([invoice, other], "piv_thing")["synonyms"] == ["Bill", "claim"]
  end

  test "the history table of a framework table is the framework's; what is no resource has no name" do
    alias SamenCore.Support.Versioning.Contact
    refute Samen.Info.framework?(Contact)
    refute Samen.Info.framework?(Contact.Version)
    assert Samen.Info.framework?(SamenCore.Support.TagsFixture.Tag)
    assert "version" in Synonyms.app_names([Contact.Version])
    assert Synonyms.app_names([Enum, nil, "Bill"]) == MapSet.new()
  end

  test "every resource the framework declares says so, and no other declaration does" do
    root = Path.expand("../..", __DIR__)
    files = Path.wildcard(Path.join(root, "{samen_core,samen_web}/lib/**/*.ex"))

    declared =
      for file <- files, opts <- uses(File.read!(file)), is_list(opts), do: {Path.relative_to(file, root), opts[:framework]}

    assert length(declared) > 85
    assert for({file, mark} <- declared, mark != true, do: file) == []

    apps = Path.wildcard(Path.join(root, "{demo,driftwood,pawchart}/lib/**/*.ex"))
    own = for file <- apps, opts <- uses(File.read!(file)), is_list(opts), do: {Path.relative_to(file, root), opts[:framework]}
    assert own != []
    assert for({file, mark} <- own, mark != nil, do: file) == []
  end

  # the options of each `use Samen.Resource` written as code (a text that quotes one is no node)
  defp uses(source) do
    {_ast, found} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {:use, _, [{:__aliases__, _, [:Samen, :Resource]}, opts]} = node, acc -> {node, [opts | acc]}
        node, acc -> {node, acc}
      end)

    found
  end
end
