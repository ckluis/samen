defmodule Samen.Identity.Language do
  @moduledoc """
  The language of a person or an organization, from what is stored: `language` on the `User` and the `Org` of Identity.
  `Samen.Identity.Reader` says whose choice counts, and answers with the language and the time zone in one read.

  An app that offers one language has nothing to choose, and nothing is read.
  """

  alias Samen.Identity.Reader
  alias Samen.Languages

  @type mods :: Reader.mods()
  @type person :: Reader.person()

  @doc "The language of a person (`Samen.Identity.Reader.of_person/3`)."
  @spec of_person(mods(), person(), String.t() | nil) :: Languages.language()
  def of_person(mods, person, org_id \\ nil), do: choose(fn -> Reader.of_person(mods, person, org_id) end)

  @doc "The language of who receives a mail or a notice (`Samen.Identity.Reader.of_recipient/2`)."
  @spec of_recipient(String.t() | nil, String.t() | nil) :: Languages.language()
  def of_recipient(org_id, recipient_id \\ nil), do: choose(fn -> Reader.of_recipient(org_id, recipient_id) end)

  @doc "The default language of an organization (`Samen.Identity.Reader.of_organization/2`)."
  @spec of_organization(mods(), String.t() | nil) :: Languages.language()
  def of_organization(mods, org_id), do: choose(fn -> Reader.of_organization(mods, org_id) end)

  defp choose(reader), do: if(Languages.choice?(), do: reader.().language, else: Languages.default())
end
