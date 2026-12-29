defmodule Samen.Identity.OfferedLanguage do
  @moduledoc false
  # The `language` of a person or an organization is one the app offers (`Samen.Languages.offered/0`), or empty: then the next one in
  # `Samen.Identity.Language`'s order counts. A row keeps a language the app stopped offering, and can be saved with it.
  use Ash.Resource.Validation
  use Gettext, backend: Samen.Gettext

  @impl true
  def validate(changeset, _opts, _context) do
    language = Ash.Changeset.get_attribute(changeset, :language)

    if not Ash.Changeset.changing_attribute?(changeset, :language) or is_nil(language) or Samen.Languages.offered?(language),
      do: :ok,
      else: {:error, field: :language, message: gettext("is not a language this app offers")}
  end

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)
end
