defmodule Samen.Identity.SlugFree do
  @moduledoc false
  # `Identity.Org` validation (`:create`, `:update` and `:open_account`): a slug being SET must not already be taken, either as
  # another org's `slug` (compared trimmed and case-insensitively) or as another org's `id`. An update that leaves the org's own slug as it is is not checked, and an update never collides with the org's own row.
  #
  # An account's slug is how a host names the tenant it stands for (driftwood's `Directory.orgs/0` keys the
  # workspace switcher by slug), so a second row carrying an existing tenant's slug or id would render a forged name
  # under that tenant. A blank slug is left alone.
  #
  # On `:update` two more rules hold, because the slug of a filed organisation can name the tenant the account stands for
  # (`Samen.Identity.AccountRef`): an organisation filed under another one keeps the slug it was opened with (any change,
  # an empty one included, is refused), and an organisation filed under none does not take a UUID other than its own id. Both are decided
  # on the stored row, and a read of it that fails refuses the write.
  #
  # The uniqueness probe is a bare existence check over the whole org table (it must SEE rows of every org to refuse
  # a collision, so it cannot run under the actor's org filter) and returns only a boolean refusal. A probe that
  # FAILS refuses the write (fail closed): an unverifiable slug is not a free one.
  use Ash.Resource.Change

  require Ash.Query

  alias Samen.Identity.AccountRef
  alias Samen.RowSecurity

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      changeset = if changing_on_update?(changeset), do: check_reference(changeset), else: changeset

      case Ash.Changeset.get_attribute(changeset, :slug) do
        slug when changeset.valid? and is_binary(slug) and slug != "" ->
          if changing?(changeset), do: check(changeset, slug), else: changeset

        _ ->
          changeset
      end
    end)
  end

  defp changing_on_update?(changeset), do: changeset.action_type == :update and changing?(changeset)

  # The stored row decides, not the record in hand: that one may have been read before the account was filed, or without
  # `slug` or `org_id` (re-sending the same slug on such a record is a change to Ash).
  defp check_reference(changeset) do
    slug = Ash.Changeset.get_attribute(changeset, :slug)

    case stored(changeset) do
      {:ok, %{slug: ^slug}} -> changeset
      {:ok, %{id: id, org_id: org_id}} when org_id in [nil, id] -> check_own_uuid(changeset, slug, id)
      {:ok, _filed} -> Ash.Changeset.add_error(changeset, field: :slug, message: "is set when the account is opened and does not change")
      :error -> Ash.Changeset.add_error(changeset, field: :slug, message: "could not be checked")
    end
  end

  defp check_own_uuid(changeset, slug, id) do
    if AccountRef.uuid(slug) in [nil, id],
      do: changeset,
      else: Ash.Changeset.add_error(changeset, field: :slug, message: "cannot be the id of another organization")
  end

  defp stored(%{resource: resource, data: %{id: id}}) do
    # authz-scope: the row being updated, by its own id (<=1 row); only its slug and org_id decide the refusal
    case resource |> Ash.Query.filter(id == ^id) |> Ash.Query.select([:id, :slug, :org_id]) |> Ash.read_one(authorize?: false) do
      {:ok, %{} = row} -> {:ok, row}
      _ -> :error
    end
  end

  # An update that leaves the slug as it is has nothing to check (the org holds its own slug). A create, or an
  # update that sets a different slug, is checked against every OTHER org.
  defp changing?(%{action_type: :update} = changeset), do: Ash.Changeset.changing_attribute?(changeset, :slug)
  defp changing?(_changeset), do: true

  defp check(changeset, slug) do
    resource = changeset.resource
    # compared trimmed and case-insensitively on BOTH sides, so `Acme` / ` acme ` collide with `acme`. Stored slugs
    # are not rewritten and no format is imposed: this only widens what counts as "the same slug".
    normalized = slug |> String.trim() |> String.downcase()

    query =
      case Ecto.UUID.cast(normalized) do
        {:ok, uuid} ->
          Ash.Query.filter(resource, fragment("lower(regexp_replace(?, '^\\s+|\\s+$', '', 'g'))", slug) == ^normalized or id == ^uuid)

        :error ->
          Ash.Query.filter(resource, fragment("lower(regexp_replace(?, '^\\s+|\\s+$', '', 'g'))", slug) == ^normalized)
      end

    # An update never collides with the org's OWN row (its slug, or its id used as its slug), whether or not `slug`
    # is loaded on the record in hand: the id is always there. Another org's id is still refused.
    query =
      case changeset do
        %{action_type: :update, data: %{id: id}} when not is_nil(id) -> Ash.Query.filter(query, id != ^id)
        _ -> query
      end

    # authz-scope: uniqueness probe over ALL orgs (a collision with another tenant's row must be visible to be refused); boolean only
    case RowSecurity.across("a name is taken by any organization", fn -> Ash.exists(query, authorize?: false) end) do
      {:ok, false} -> changeset
      {:ok, true} -> Ash.Changeset.add_error(changeset, field: :slug, message: "is already taken")
      {:error, _} -> Ash.Changeset.add_error(changeset, field: :slug, message: "could not be checked")
    end
  end
end
