defmodule Samen.Identity.AccountRef do
  @moduledoc """
  The one rule that says which tenant an account row stands for. The operator console joins billing customers, admin
  contacts, desk tickets and activity to an account by this reference, and its act-as and impersonation links carry it.

    * an organisation filed under no organisation (`org_id` empty: a person signed it up) is its own tenant: its `id`;
    * an organisation filed under the operator whose `slug` is a UUID stands for the tenant with that id (the
      back-reference the operator's own book writes);
    * any other filed organisation (opened in the console) is its own tenant: its `id`.

  A slug that is not a UUID is a display name and never a reference. The slug of a filed organisation is written when the
  account is opened and `Org :update` does not change it (`Samen.Identity.SlugFree`), so no tenant input decides the
  reference.
  """

  require Ash.Query

  @doc "The tenant id `org` stands for. `org_id` and `slug` must be loaded: a row without them raises."
  @spec of(map()) :: String.t()
  def of(%{id: id, org_id: nil}), do: id

  def of(%{id: id, org_id: org_id, slug: slug}) when is_binary(org_id) and (is_binary(slug) or is_nil(slug)),
    do: uuid(slug) || id

  def of(%{id: id}), do: raise(ArgumentError, "the account reference of organisation #{id} needs org_id and slug loaded")

  @doc """
  `[{tenant id, name}]` for the workspace directory of a book of account rows. An account with no slug is not in it: nothing
  names a workspace for it yet.
  """
  @spec directory([map()]) :: [{String.t(), String.t()}]
  def directory(orgs) do
    for %{slug: slug, name: name} = org <- orgs, is_binary(slug) and String.trim(slug) != "", do: {of(org), name}
  end

  @doc """
  The query for the account rows of a workspace directory, with what a page asks of it: the rows `directory/1` lists, by name.

    * `:ids`: only the accounts that stand for these tenants;
    * `:limit`: the first so many.

  A function an app names as `:org_directory` passes on the list it is called with, so that a page reads the names it shows and not
  the whole book.
  """
  @spec asked(Ash.Query.t() | module(), keyword()) :: Ash.Query.t()
  def asked(query, opts) do
    query
    |> Ash.Query.ensure_selected([:name, :slug, :org_id])
    |> Ash.Query.filter(fragment("btrim(coalesce(?, '')) <> ''", slug))
    |> standing_for(opts[:ids])
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> then(&if(opts[:limit], do: Ash.Query.limit(&1, opts[:limit]), else: &1))
  end

  # the rule of `of/1`, in the database
  defp standing_for(query, nil), do: query

  defp standing_for(query, ids) do
    ids = ids |> Enum.map(&uuid/1) |> Enum.reject(&is_nil/1)
    named = "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"

    Ash.Query.filter(
      query,
      (not is_nil(org_id) and fragment("lower(btrim(?)) = ANY(?::text[])", slug, ^ids)) or
        (id in ^ids and (is_nil(org_id) or not fragment("lower(btrim(?)) ~ ?::text", slug, ^named)))
    )
  end

  @doc """
  `text` as a normalised UUID (trimmed, lower case), or `nil`. Only the 36-character text form counts: `Ecto.UUID.cast/1`
  also takes any 16-byte string as a raw UUID, which a 16-character slug is.
  """
  @spec uuid(term()) :: String.t() | nil
  def uuid(text) when is_binary(text) do
    trimmed = String.trim(text)

    with 36 <- byte_size(trimmed), {:ok, uuid} <- Ecto.UUID.cast(trimmed) do
      uuid
    else
      _ -> nil
    end
  end

  def uuid(_), do: nil

  @doc "A reference written on a customer, handle or ticket, in the form `of/1` returns: a UUID normalised, other text as it is."
  @spec key(term()) :: term()
  def key(ref), do: uuid(ref) || ref
end
