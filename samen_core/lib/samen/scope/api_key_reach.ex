defmodule Samen.Scope.ApiKeyReach do
  @moduledoc """
  What the scopes of an app's API keys open, after Billing and Support became one set of tables (`docs/upgrade/from-v0.1.0.md` step D83).

  A scope names a family, which is the last segment of the module a resource's domain is, or was before the app moved it
  (`Samen.Scope.ApiKey.family/1`). A suite the app had once keeps that name. One the app had twice has two former domains and goes by the
  name of the first: `billing`, and not `operator`. A key that says `operator` keeps its scope and opens what is published under
  `operator` still. This lists those keys, and each key with a name that opens nothing.

  It reads, and changes nothing. It never prints a key or its digest: a key is named by its id and its organisation.

      mix samen.api_keys.reach
      bin/my_app eval 'Samen.Scope.ApiKeyReach.command(MyApp.Repo)'
  """

  require Ash.Query

  alias Samen.Scope.ApiKey
  alias Samen.Suite.Names

  @type name :: %{name: String.t(), actions: [String.t()], reaches: [String.t()], former: module() | nil}
  @type row :: %{id: String.t(), org_id: String.t(), plane: atom(), scopes: [name()]}

  @doc """
  The live keys that somebody has to look at, by organisation and id. For each name in a key's scopes, `reaches` has the
  `family.type` names of the resources it opens (`["all"]` for `all`), and `former` is the second former domain of a suite when the
  name is its family.
  """
  @spec list(DateTime.t()) :: [row()]
  def list(now \\ DateTime.utc_now()) do
    domains = Samen.HostDomains.registry()
    published = ApiKey.Grammar.catalogue(domains)
    merged = for suite <- Names.suites(), from = suite.__samen_suite__()[:merged_from], into: %{}, do: {from |> Module.split() |> List.last() |> Macro.underscore(), from}

    rows =
      for keys <- key_resources(domains), key <- live(keys, now), scopes = Enum.map(key.scopes || %{}, &name(&1, published, merged)),
          Enum.any?(scopes, &(&1.former != nil or &1.reaches == [])),
          do: %{id: key.id, org_id: key.org_id, plane: key.plane, scopes: Enum.sort_by(scopes, & &1.name)}

    Enum.sort_by(rows, &{&1.org_id, &1.id})
  end

  defp key_resources(domains) do
    for domain <- domains, resource <- Ash.Domain.Info.resources(domain), List.last(Module.split(resource)) == "ApiKey", Ash.Resource.Info.attribute(resource, :scopes), uniq: true, do: resource
  end

  defp live(keys, now) do
    # authz-scope: the operator's list over ALL orgs, printed by `mix samen.api_keys.reach`; ids, plane and scopes only, no digest and no name of a key
    keys
    |> Ash.Query.filter(is_nil(revoked_at) and (is_nil(expires_at) or expires_at > ^now))
    |> Ash.Query.select([:id, :org_id, :plane, :scopes])
    |> Ash.read!(authorize?: false)
  end

  defp name({key, actions}, published, merged) do
    name = to_string(key)
    [family | type] = String.split(name, ".", parts: 2)

    reaches =
      cond do
        name == "all" -> ["all"]
        type == [] -> for type <- Map.get(published, family, []), do: "#{family}.#{type}"
        hd(type) in Map.get(published, family, []) -> [name]
        true -> []
      end

    %{name: name, actions: actions |> List.wrap() |> Enum.map(&to_string/1), reaches: reaches, former: merged[family]}
  end

  @doc "`list/1` as lines for a person."
  @spec format([row()]) :: [String.t()]
  def format([]), do: ["Every live API key names what this app publishes. Nothing to do."]

  def format(rows) do
    lines =
      for row <- rows, line <- ["key #{row.id} of organisation #{row.org_id} (#{row.plane}):" | Enum.map(row.scopes, &line/1)], do: line

    ["#{length(rows)} live API key(s) to look at. Nothing was changed: each key keeps its scopes." | lines] ++
      ["To give a client another scope, make a new key on the organisation's API-key page and revoke the old one."]
  end

  defp line(scope) do
    opens = if scope.reaches == [], do: "nothing", else: Enum.join(scope.reaches, ", ")
    former = if scope.former, do: " (the resources that moved out of #{inspect(scope.former)} are not under this name)", else: ""
    "  #{scope.name} [#{Enum.join(scope.actions, ", ")}] opens #{opens}#{former}"
  end

  @doc "Prints the list for the database of `repo`. For a release without Mix; `mix samen.api_keys.reach` calls it too."
  @spec command(module(), (String.t() -> any())) :: :ok
  def command(repo, say \\ &IO.puts/1) do
    {:ok, lines, _} = Ecto.Migrator.with_repo(repo, fn _repo -> format(list()) end)
    Enum.each(lines, say)
  end
end
