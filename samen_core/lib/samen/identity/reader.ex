defmodule Samen.Identity.Reader do
  @moduledoc """
  How a person reads: the language and the time zone of a person or an organization, from what is stored on the `User` and the `Org` of
  Identity, in one read.

  For each of the two, a person's own choice comes first, then the default of the organization, then the app's (`Samen.Languages.resolve/1`,
  `Samen.TimeZones.resolve/1`). A stored value that the app does not offer, or that is no time zone, counts as not set.
  `Samen.Identity.Language` and `Samen.Identity.TimeZone` answer with one of the two.

  A mail or a notice to a person is written for the one who **receives** it, never for the one who caused it: ask here for the recipient, and
  word the text in `as/2`.

  A read that fails is reported by name and answers with the app's defaults: a mail in another language is better than none.

  `mods` holds the Identity resource `:user` of the app, and `:org` when that is not the `Org` beside it.
  """

  require Ash.Query

  alias Samen.RowSecurity
  alias Samen.{Languages, TimeZones}
  alias Samen.Identity.ActiveMember
  alias Samen.Observability.Failure
  alias Samen.Suite.Names

  @identity Samen.Scopes.Identity
  @fields [:language, :time_zone]

  # one row for each organization a person belongs to; what comes after these is not read
  @max_users 100

  @type t :: %{language: Languages.language(), time_zone: TimeZones.zone()}
  @type mods :: %{required(:user) => module(), optional(:org) => module(), optional(atom()) => module()}
  @type person :: {:credential, String.t()} | {:user, String.t()}

  @doc """
  How a person reads: a sign-in credential, or one `User` row. A person has a row, and may have chosen, for each organization. With `org_id`
  only that organization counts. Without it, the first row with a choice does, the oldest first.
  """
  @spec of_person(mods(), person(), String.t() | nil) :: t()
  def of_person(%{user: user} = mods, person, org_id \\ nil) do
    resolve(org_id, fn ->
      users = users(user, person, org_id)
      users ++ orgs(mods, Enum.map(users, & &1.org_id))
    end)
  end

  @doc """
  How the one who gets a mail or a notice reads, for a sender that no request brought the `mods` to: `recipient_id` is a `User` of the
  organization, or somebody or something else, such as a subscriber or the organization itself, and then the organization's defaults count.

  The app's Identity is found beside the memberships it names for `Samen.Identity.ActiveMember`, else it is the framework's own when the app
  runs it. An app that has neither writes with its own defaults.
  """
  @spec of_recipient(String.t() | nil, String.t() | nil) :: t()
  def of_recipient(org_id, recipient_id \\ nil) do
    resolve(org_id, fn ->
      case mods() do
        nil -> []
        mods -> if(recipient_id in [nil, org_id], do: [], else: users(mods.user, {:user, recipient_id}, org_id)) ++ orgs(mods, [org_id])
      end
    end)
  end

  @doc "The defaults of an organization: for a text to somebody who is no user of the app, such as an invited person."
  @spec of_organization(mods(), String.t() | nil) :: t()
  def of_organization(mods, org_id), do: resolve(org_id, fn -> orgs(mods, [org_id]) end)

  @doc "Run `fun` in the language and the time zone of `reader`, and go back to those before."
  @spec as(t(), (-> result)) :: result when result: term()
  def as(%{language: language, time_zone: time_zone}, fun) when is_function(fun, 0),
    do: Languages.with_language(language, fn -> TimeZones.with_zone(time_zone, fun) end)

  defp resolve(org_id, stored) do
    rows = read(org_id, stored)
    %{language: rows |> Enum.map(& &1.language) |> Languages.resolve(), time_zone: rows |> Enum.map(& &1.time_zone) |> TimeZones.resolve()}
  end

  defp read(org_id, stored) do
    RowSecurity.across("the organizations of an account", fn ->
      stored.()
    end)
  rescue
    e ->
      Failure.report(:person_language, org_id, e)
      []
  end

  defp mods do
    case ActiveMember.seam() do
      membership when is_atom(membership) and not is_nil(membership) -> %{user: beside(membership, "User"), org: beside(membership, "Org")}
      _a_function_or_none -> if Names.runs?(@identity), do: %{user: Names.resource(@identity, User), org: Names.resource(@identity, Org)}
    end
  end

  defp users(user, person, org_id) do
    user
    |> person(person)
    |> in_org(org_id)
    |> Ash.Query.select([:id, :org_id | @fields])
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(@max_users)
    # authz-scope: system read of a person's own language and time zone, keyed on the unique credential or user id
    |> Ash.read!(authorize?: false)
  end

  defp person(user, {:credential, id}), do: Ash.Query.filter(user, credential_id == ^id)
  defp person(user, {:user, id}), do: Ash.Query.filter(user, id == ^id)

  defp in_org(query, nil), do: query
  defp in_org(query, org_id), do: Ash.Query.filter(query, org_id == ^org_id)

  # in the order of `ids`
  defp orgs(mods, ids) do
    case Enum.filter(ids, &is_binary/1) do
      [] ->
        []

      ids ->
        found =
          mods
          |> org()
          |> Ash.Query.filter(id in ^ids)
          |> Ash.Query.select([:id | @fields])
          # authz-scope: system read of the defaults of the organizations a person belongs to, keyed on their ids
          |> Ash.read!(authorize?: false)
          |> Map.new(&{&1.id, &1})

        for id <- ids, org = found[id], do: org
    end
  end

  defp org(%{org: org}), do: org
  defp org(%{user: user}), do: beside(user, "Org")

  # the resource of the same Identity
  defp beside(resource, name), do: resource |> Module.split() |> List.replace_at(-1, name) |> Module.safe_concat()
end
