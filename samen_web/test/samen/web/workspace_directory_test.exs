defmodule Samen.Web.WorkspaceDirectoryTest do
  @moduledoc "The workspace switcher and the names in the header of a page, over a directory of many workspaces: a page reads the names it shows."
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Identity.AccountRef
  alias Samen.Scopes.Identity.Org
  alias Samen.Web.CurrentOrg
  alias Samen.WebTest.Crowd
  alias Samen.WebTest.Operator.Seeds, as: OpSeeds

  @many 120

  # the directory of an app, as `driftwood/lib/driftwood/directory.ex` has it
  def orgs(operator, opts \\ []), do: Org |> Ash.Query.filter(org_id == ^operator and id != ^operator) |> AccountRef.asked(opts) |> Ash.read!(authorize?: false) |> AccountRef.directory()
  # one that answers with all it has
  def all_orgs(operator), do: orgs(operator)

  defp crm(labels), do: Samen.Web.Mount.new(:crm, Samen.Scopes.Crm, Samen.WebTest.Repo, plane: Samen.Web.Plane.tenant(), labels: labels)

  setup do
    book = OpSeeds.seed_all(tenants: 1)
    [account] = book.accounts
    refs = for _ <- 1..@many, do: Ash.UUID.generate()
    # by slug a tenant's id, in the three ways it is written; the last few have a slug of their own, or none
    slugs = for {ref, g} <- Enum.with_index(refs, 1), do: Enum.at([ref, String.upcase(ref), " " <> ref, ref, "name-#{g}", ""], if(g > 114, do: 4 + rem(g, 2), else: rem(g, 3)))
    names = for g <- 1..@many, do: "Zed #{String.pad_leading("#{g}", 3, "0")}"
    ids = Crowd.copies!(account.account_org, @many, %{name: {:each, names}, slug: {:each, slugs}})
    operator = book.operator_org_id
    mount = crm(%{org_directory: {__MODULE__, :orgs, [operator]}, title: "CRM"})
    %{operator: operator, mount: mount, refs: refs, ids: ids, names: names, first: account}
  end

  test "the directory answers for a few ids and for the first few as the whole one does", %{operator: operator, refs: refs, ids: ids} do
    all = orgs(operator)
    assert length(all) == @many + 1 - 3
    assert orgs(operator, limit: 7) == Enum.take(all, 7)

    for id <- refs ++ ids ++ ["not-an-id"], do: assert(orgs(operator, ids: [id]) == Enum.filter(all, &(elem(&1, 0) == id)))
    assert orgs(operator, ids: Enum.take(refs, 3) |> Enum.map(&String.upcase/1)) |> length() == 3
    assert orgs(operator, ids: []) == []
  end

  test "a page reads the first 50 workspaces and the name it shows", %{mount: mount, refs: refs, names: names} do
    current = Enum.at(refs, 100)
    render = fn -> %{mount: mount, org_id: current, return_to: "/crm", __changed__: %{}} |> CurrentOrg.switcher() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary() end
    {html, rows} = Crowd.rows(render)
    # 51 for the list, to know that there are more, and one for the name
    assert rows == 52
    assert html =~ Enum.at(names, 100) and html =~ Enum.at(names, 30)
    assert length(Regex.scan(~r/class="ws-switcher-form"/, html)) == 50
    assert html =~ "Find another under Accounts" and html =~ ~s(href="/operator/accounts")

    assert {name, 1} = Crowd.rows(fn -> CurrentOrg.name(mount, current) end)
    assert name == Enum.at(names, 100)
    assert {false, 1} = Crowd.rows(fn -> CurrentOrg.no_org?(mount, nil) end)
    assert {"CRM", 0} = Crowd.rows(fn -> CurrentOrg.name(mount, Ash.UUID.generate()) end)
  end

  test "a directory that takes no options answers as before, once for each question", %{operator: operator, refs: refs, names: names} do
    mount = crm(%{org_directory: {__MODULE__, :all_orgs, [operator]}})
    assert CurrentOrg.name(mount, Enum.at(refs, 100)) == Enum.at(names, 100)
    assert length(CurrentOrg.switcher_orgs(mount, 51)) == 51
    assert length(CurrentOrg.switcher_orgs(mount)) == @many + 1 - 3
  end

  test "an operator whose rights cover some accounts finds them all, wherever they stand in the alphabet", %{operator: operator, refs: refs} do
    mine = MapSet.new(Enum.slice(refs, 90, 4))
    Application.put_env(:samen_web, :fleet_resolution, {__MODULE__, :scope, [mine]})
    on_exit(fn -> Application.delete_env(:samen_web, :fleet_resolution) end)
    mount = build_operator_mount(operator, labels: %{otp_app: :samen_web})
    assert mount |> CurrentOrg.switcher_orgs(51) |> MapSet.new(&elem(&1, 0)) == mine
  end

  def scope(accounts, _principal), do: {:accounts, accounts}
end
