defmodule Samen.Identity.TimeZone do
  @moduledoc """
  The time zone of a person or an organization, from what is stored: `time_zone` on the `User` and the `Org` of Identity.
  `Samen.Identity.Reader` says whose choice counts, and answers with the language and the time zone in one read.

  Unlike a language there is always something to choose, so each call reads.
  """

  alias Samen.Identity.Reader
  alias Samen.TimeZones

  @doc "The zone of a person (`Samen.Identity.Reader.of_person/3`)."
  @spec of_person(Reader.mods(), Reader.person(), String.t() | nil) :: TimeZones.zone()
  def of_person(mods, person, org_id \\ nil), do: Reader.of_person(mods, person, org_id).time_zone

  @doc "The zone of who receives a mail or a notice; without a recipient, that of the organization (`Samen.Identity.Reader.of_recipient/2`)."
  @spec of_recipient(String.t() | nil, String.t() | nil) :: TimeZones.zone()
  def of_recipient(org_id, recipient_id \\ nil), do: Reader.of_recipient(org_id, recipient_id).time_zone

  @doc "The default zone of an organization (`Samen.Identity.Reader.of_organization/2`)."
  @spec of_organization(Reader.mods(), String.t() | nil) :: TimeZones.zone()
  def of_organization(mods, org_id), do: Reader.of_organization(mods, org_id).time_zone
end
