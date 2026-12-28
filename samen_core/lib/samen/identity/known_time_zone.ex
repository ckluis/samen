defmodule Samen.Identity.KnownTimeZone do
  @moduledoc false
  # The time zone in `attribute` is one the database of the zones knows (`Samen.TimeZones.known?/1`), or empty: then the next one counts. A row
  # whose zone the database dropped can be saved with it.
  use Ash.Resource.Validation
  use Gettext, backend: Samen.Gettext

  @impl true
  def init(opts), do: if(is_atom(opts[:attribute]) and opts[:attribute] != nil, do: {:ok, opts}, else: {:error, "`attribute:` names the attribute with the zone"})

  @impl true
  def validate(changeset, [attribute: attribute], _context) do
    zone = Ash.Changeset.get_attribute(changeset, attribute)

    if not Ash.Changeset.changing_attribute?(changeset, attribute) or is_nil(zone) or Samen.TimeZones.known?(zone),
      do: :ok,
      else: {:error, field: attribute, message: gettext("is not a time zone, such as Europe/Amsterdam")}
  end

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)
end
