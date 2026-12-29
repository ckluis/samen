defmodule Samen.UI.Errors do
  @moduledoc false
  # What a form says under a field, in the language of the page: `text({"must be greater than %{greater_than}", greater_than: 0})`.
  #
  # A validation of Ash, of the framework or of the app says it in English, which is also what is stored in the translations: the domain `errors`
  # (`priv/gettext/errors.pot`). A message that is not in there is shown as it is; the app adds it to `errors.po` of its language, or a translation of
  # its own words with `dgettext_noop("errors", "…")`.
  use Gettext, backend: Samen.Web.Gettext

  @doc "The messages that have a place in the translations."
  @spec all() :: [String.t()]
  def all do
    [
      dgettext_noop("errors", "is required"),
      dgettext_noop("errors", "is invalid"),
      dgettext_noop("errors", "has already been taken"),
      dgettext_noop("errors", "does not exist"),
      dgettext_noop("errors", "is not a valid address"),
      dgettext_noop("errors", "is not a valid range"),
      dgettext_noop("errors", "cannot be casted to decimal"),
      dgettext_noop("errors", "cannot be casted to float"),
      dgettext_noop("errors", "confirmation did not match value"),
      dgettext_noop("errors", "could not be checked"),
      dgettext_noop("errors", "could not be saved right now — try again"),
      dgettext_noop("errors", "could not be parsed"),
      dgettext_noop("errors", "at least %{at_least} of %{keys} must be present"),
      dgettext_noop("errors", "at most %{at_most} of %{keys} must be present"),
      dgettext_noop("errors", "exactly %{exactly} of %{keys} must be present"),
      dgettext_noop("errors", "expected one of %{values}"),
      dgettext_noop("errors", "length must be greater than or equal to %{min}"),
      dgettext_noop("errors", "length must be less than or equal to %{max}"),
      dgettext_noop("errors", "must be a datetime, got a date"),
      dgettext_noop("errors", "must be a list"),
      dgettext_noop("errors", "must be absent"),
      dgettext_noop("errors", "must be an integer"),
      dgettext_noop("errors", "must be equal to %{is_equal}"),
      dgettext_noop("errors", "must be greater than %{greater_than}"),
      dgettext_noop("errors", "must be greater than or equal to %{greater_than_or_equal_to}"),
      dgettext_noop("errors", "must be greater than or equal to %{min}"),
      dgettext_noop("errors", "must be in %{list}"),
      dgettext_noop("errors", "must be less than %{less_than}"),
      dgettext_noop("errors", "must be less than or equal to %{less_than_or_equal_to}"),
      dgettext_noop("errors", "must be less than or equal to %{max}"),
      dgettext_noop("errors", "must be nil"),
      dgettext_noop("errors", "must be one of %{values}"),
      dgettext_noop("errors", "must be positive"),
      dgettext_noop("errors", "must be present"),
      dgettext_noop("errors", "must equal %{value}"),
      dgettext_noop("errors", "must have %{max} or fewer items"),
      dgettext_noop("errors", "must have %{min} or more items"),
      dgettext_noop("errors", "must have length of at least %{min}"),
      dgettext_noop("errors", "must have length of at most %{max}"),
      dgettext_noop("errors", "must have length of between %{min} and %{max}"),
      dgettext_noop("errors", "must have length of exactly %{exact}"),
      dgettext_noop("errors", "must have length of no more than %{max}"),
      dgettext_noop("errors", "must have no more than %{precision} significant digits"),
      dgettext_noop("errors", "must have no more than %{scale} decimal places"),
      dgettext_noop("errors", "must match the pattern %{regex}"),
      dgettext_noop("errors", "must not be before starts_at"),
      dgettext_noop("errors", "must not be equal to %{is_not_equal}"),
      dgettext_noop("errors", "must not be nil"),
      dgettext_noop("errors", "must not be present"),
      dgettext_noop("errors", "must not equal %{value}"),
      dgettext_noop("errors", "only a pending invitation can be revoked")
    ]
  end

  @doc """
  One error of a form's field. Every shape has a text: a value that cannot be printed is inspected, an exception shows its message, and anything else is
  "is invalid", because an unknown term may carry what somebody typed.
  """
  @spec text(term()) :: String.t()
  def text({message, vars}) when is_binary(message) and (is_list(vars) or is_map(vars)) do
    Enum.reduce(vars, translated(message, vars), fn
      {key, value}, text -> String.replace(text, "%{#{key}}", fn _ -> printed(value) end)
      _other, text -> text
    end)
  end

  def text({message, _vars}) when is_binary(message), do: translated(message, [])
  def text(message) when is_binary(message), do: translated(message, [])
  def text(%{message: message}) when is_binary(message), do: translated(message, [])
  def text(atom) when is_atom(atom) and not is_nil(atom), do: Samen.UI.Names.name(atom)
  def text(_other), do: gettext("is invalid")

  # Each place `%{min}` is given itself as its value: `text/1` fills it, in a translation as in a message that has none.
  defp translated(message, vars) do
    places = for {name, _} when is_atom(name) <- vars, into: %{}, do: {name, "%{#{name}}"}

    case Samen.Web.Gettext.lgettext(Gettext.get_locale(Samen.Web.Gettext), "errors", nil, message, places) do
      {:ok, translation} -> translation
      {:missing_bindings, partly, _names} -> partly
      {:default, _same} -> message
    end
  end

  # A list prints as the text it holds, when that is all it holds; a list of anything else (a list of modules, an improper list) is inspected.
  defp printed(value) when is_list(value) and length(value) >= 0 do
    if Enum.all?(value, &text_part?/1), do: List.to_string(value), else: inspect(value)
  end

  defp printed(value) when is_list(value), do: inspect(value)
  defp printed(value), do: if(String.Chars.impl_for(value), do: to_string(value), else: inspect(value))

  defp text_part?(part) when is_binary(part), do: String.valid?(part)
  defp text_part?(part), do: is_integer(part) and (part in 0..0xD7FF or part in 0xE000..0x10FFFF)
end
