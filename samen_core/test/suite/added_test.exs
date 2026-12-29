defmodule Samen.Suite.AddedTest do
  @moduledoc """
  A resource a later schema step brings to a suite apps have already (`added:` of `Samen.Suite`): an app that adopted the suite may leave
  it out of its map, it has its declared abbrev then, and no question about the app's former tables knows it.
  """
  use ExUnit.Case, async: false

  alias Samen.AbbrevRegistry
  alias Samen.Scopes.Support
  alias Samen.Suite.Names

  @defaults [org: "ido", api_key: "key"]
  @added [account_note: "qar"]
  @adopted [adopted_from: Demo.Identity, prefixes: [org: "doo", api_key: "dok"]]

  defp entry(config), do: Names.entry!(Samen.Scopes.Identity, @defaults, config, @added)

  defp configure(config) do
    before = Application.fetch_env(:samen_core, Support)
    Application.put_env(:samen_core, Support, config)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:samen_core, Support, value)
        :error -> Application.delete_env(:samen_core, Support)
      end
    end)
  end

  defp adopt_support do
    prefixes = for {{role, _default}, n} <- Enum.with_index(Support.__samen_suite__().defaults), do: {role, "z" <> <<?a + div(n, 26), ?a + rem(n, 26)>>}
    configure(adopted_from: Demo.SupportScope, prefixes: prefixes)
  end

  describe "the map" do
    test "of a new app and of one that adopted the suite may leave the added resource out: it has the declared abbrev" do
      assert %{prefixes: %{org: "ido", api_key: "key"}, added: %{account_note: "qar"}} = entry([])
      assert %{adopted_from: Demo.Identity, prefixes: prefixes, added: %{account_note: "qar"}} = entry(@adopted)
      assert prefixes == %{org: "doo", api_key: "dok"}
    end

    test "may give it another abbrev; CONTROL: a resource the app had stays required" do
      assert %{added: %{account_note: "zzz"}, prefixes: %{org: "ido"}} = entry(prefixes: [account_note: "zzz"])
      assert %{added: %{account_note: "zzz"}} = entry(put_in(@adopted[:prefixes][:account_note], "zzz"))
      assert_raise ArgumentError, ~r/api_key/, fn -> entry(adopted_from: Demo.Identity, prefixes: [org: "doo", account_note: "zzz"]) end
    end

    test "refuses an abbrev that another resource of the suite has, and one that is none" do
      assert_raise ArgumentError, fn -> entry(prefixes: [account_note: "ido"]) end
      assert_raise ArgumentError, fn -> entry(prefixes: [org: "qar"]) end
      assert_raise ArgumentError, fn -> entry(prefixes: [account_note: "TOOLONG"]) end
    end

    test "a suite without added resources has no such key" do
      refute Map.has_key?(Names.entry!(Samen.Scopes.Identity, @defaults, []), :added)
    end
  end

  describe "the suite Support" do
    test "lists the resource with its others, and the names of a schema step hold it" do
      assert %{added: %{account_note: abbrev}, prefixes: prefixes} = Support.__samen_suite__()
      refute Map.has_key?(prefixes, :account_note)
      assert Names.prefixes(Support).account_note == abbrev
      assert Support.default_abbrevs().account_note == "qar"
      assert Support.AccountNote in Ash.Domain.Info.resources(Support)
      assert Names.resource(Support, AccountNote) == Support.AccountNote
    end

    test "an app that adopted it uses the declared abbrev for the added resource, which was never the app's" do
      adopt_support()
      assert AbbrevRegistry.authorize("qar", Support.AccountNote) == :ok
      assert {:error, _} = AbbrevRegistry.authorize("qar", Support.Ticket)
      # the registry of the app has no line for it
      assert Names.ownership(%{}, Samen.Suite.Reserved.load(), "qar", Support.AccountNote) == :ok
      assert Names.stored(Support.AccountNote) == Support.AccountNote
      assert Names.stored(Support.Ticket) == Demo.SupportScope.Ticket
      # CONTROL: the declared abbrev of a resource the app had is not given to it a second time
      assert {:error, _} = AbbrevRegistry.authorize(Support.default_abbrevs().ticket, Support.Ticket)
    end

    test "an app that has the declared abbrev on a table of its own is told to name another one" do
      before = Application.get_env(:samen_core, :host_domains)
      on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
      Application.put_env(:samen_core, :host_domains, [Support])
      registry = %{"qar" => "Demo.Quarantine.Area"}

      for config <- [[], [adopted_from: Demo.SupportScope, prefixes: [ticket: "zzz"]]] do
        configure(config)
        assert Names.clash(registry, "qar", Support.AccountNote) =~ "account_note"
      end

      # CONTROLS: an adopted resource is on the app's own abbrev, and an abbrev nobody has clashes with nothing
      assert Names.clash(%{"zzz" => "Demo.SupportScope.Ticket"}, "zzz", Support.Ticket) == nil
      assert Names.clash(%{}, "qar", Support.AccountNote) == nil
    end

    test "its record in the database is its own, and the record of the suite does not name it" do
      own = Enum.join(Names.record_added_sql("samen", Support, [:account_note]), "\n")
      assert own =~ "Samen.Scopes.Support.AccountNote"
      assert own =~ "account_note"
      refute own =~ "ticket"
      refute "samen" |> Names.record_sql(Support) |> Enum.join("\n") =~ "account_note"
      assert Enum.join(Names.forget_added_sql("samen", Support, [:account_note]), "\n") =~ "Samen.Scopes.Support.AccountNote"
    end
  end
end
