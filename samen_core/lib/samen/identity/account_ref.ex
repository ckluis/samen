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
