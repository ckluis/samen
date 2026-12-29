defmodule Samen.Web.OperatorFields do
  @moduledoc """
  The operator's own fields (`Samen.OperatorFields`) on a page: the section that shows them, the inputs of a form, and the values a
  form or a cell makes of them. The generic record screen, the CSV module and the company page of the CRM all use this one module.

  A page that shows a record calls two components:

      <OperatorFields.more_fields resource={@resource} record={@record} />
      <OperatorFields.inputs resource={@resource} form={f} />

  Both render nothing for a resource without such fields.

  A page whose form is no `AshPhoenix.Form` makes the form of these fields with `form/4`, and asks `changes/3` what a save has to write.

  ## Masking

  The record is resolved on the acting plane by the read behind the page (`Samen.Api.PiiResolution`). A value that is not for this
  viewer passes through `text/2` as it is and renders as `••••`, and its input is the read-only one of `Samen.UI.form_field/1`.
  Nothing here opens a token.

  ## Who writes

  `inputs/1` offers the fields declared `written_by: :tenant`. A field that only the operator writes is shown and has no input;
  the resource itself refuses it (`Samen.Policy.OperatorFieldRefused`), whatever a request carries.
  """
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.Web.ObjectRef.FieldValue, only: [opaque: 1]

  alias Phoenix.HTML.FormField
  alias Samen.Pii.Plaintext
  alias Samen.Type.Address

  defp address, do: [line1: gettext("Street"), line2: gettext("Street, second line"), postal_code: gettext("Postal code"), city: gettext("City"), region: gettext("Region"), country: gettext("Country (two letters)")]

  @doc "The operator's fields of `resource`, in the order they were declared."
  @spec fields(module()) :: [Samen.OperatorFields.field()]
  def fields(resource), do: Samen.Info.operator_fields(resource)

  # the ones a person of the organisation may fill in
  defp writable(resource), do: Enum.filter(fields(resource), &(&1.written_by == :tenant))

  # ---------------------------------------------------------------------------
  # Values

  @doc "What a page shows of `value`: the text in the form of the field's type, or the value itself when it is not for this viewer."
  @spec text(Samen.OperatorFields.field(), term()) :: String.t() | struct()
  def text(_field, value) when opaque(value), do: value
  def text(_field, %Ash.ForbiddenField{}), do: Samen.Masked.mask()
  def text(_field, nil), do: ""
  def text(%{type: :boolean}, value), do: if(to_string(value) == "true", do: gettext("Yes"), else: gettext("No"))
  def text(%{type: type}, value) when type in [:choice, :priority], do: value |> to_string() |> words()

  def text(%{type: :address}, value) do
    parts = address(value)
    for({part, _} <- address(), text = parts[part], text not in [nil, ""], do: text) |> Enum.join(", ")
  end

  def text(field, value), do: input_value(field, value)

  # what the input of the field holds: a text its type reads back
  defp input_value(field, %Plaintext{value: value}), do: input_value(field, value)
  defp input_value(_field, nil), do: nil
  defp input_value(_field, %Money{currency: currency, amount: amount}), do: money(currency, amount)
  defp input_value(_field, %Decimal{} = value), do: Decimal.to_string(value, :normal)

  defp input_value(%{type: :money}, value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, %{"currency" => currency, "amount" => amount}} -> money(currency, amount)
      _ -> value
    end
  end

  defp input_value(%{type: :duration}, value) do
    case Integer.parse(to_string(value)) do
      {seconds, ""} -> [second: seconds] |> Duration.new!() |> Duration.to_iso8601()
      _ -> to_string(value)
    end
  end

  defp input_value(_field, value), do: if(String.Chars.impl_for(value), do: to_string(value), else: "")

  defp money(currency, %Decimal{} = amount), do: money(currency, Decimal.to_string(amount, :normal))
  defp money(currency, amount), do: "#{currency} #{amount}"

  # the parts of an address by name, from a stored one (JSON), a cast one or what was typed
  defp address(%Plaintext{value: value}), do: address(value)
  defp address(%Address{} = value), do: Map.from_struct(value)

  defp address(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, %{} = map} -> address(map)
      _ -> %{}
    end
  end

  defp address(%{} = map), do: Map.new(address(), fn {part, _} -> {part, map[part] || map[Atom.to_string(part)]} end)
  defp address(_), do: %{}

  defp words(text), do: Samen.UI.Names.words(text)

  @doc """
  The posted values of the fields a person may fill in, as attributes for the action: of `params`, only those fields, an empty
  input as nil, an address without its empty parts.
  """
  @spec attrs(module(), map()) :: %{atom() => term()}
  def attrs(resource, params) do
    for %{name: name} = field <- writable(resource), {:ok, value} <- [Map.fetch(params, Atom.to_string(name))], into: %{}, do: {name, given(field, value)}
  end

  @doc "`params` of a form with the operator's fields among them as `attrs/2` reads them; every other key as it was."
  @spec params(module(), map()) :: map()
  def params(resource, params), do: Map.merge(params, Map.new(attrs(resource, params), fn {name, value} -> {Atom.to_string(name), value} end))

  defp given(%{type: :address}, %{} = parts) do
    filled = for {part, value} <- parts, is_binary(value), String.trim(value) != "", into: %{}, do: {part, value}
    if filled != %{}, do: filled
  end

  defp given(_field, value) when is_binary(value), do: if(String.trim(value) != "", do: value)
  defp given(_field, value), do: value

  @doc """
  What of the posted `params` is not what `record` holds, as `attrs/2` gives it: a field that was not touched, or that this viewer sees
  masked, is not among them. `nil` stands for a record that is not there yet.
  """
  @spec changes(module(), struct() | nil, map()) :: %{atom() => term()}
  def changes(resource, record, params) do
    given = attrs(resource, params)
    for %{name: name} = field <- writable(resource), is_map_key(given, name), changed?(field, given[name], record && Map.get(record, name)), into: %{}, do: {name, given[name]}
  end

  defp changed?(_field, _given, stored) when opaque(stored) or is_struct(stored, Ash.ForbiddenField), do: false
  defp changed?(%{type: :address}, given, stored), do: parts(given) != parts(stored)
  defp changed?(field, given, stored), do: given != input_value(field, stored)

  defp parts(value), do: value |> address() |> Map.reject(fn {_part, text} -> text in [nil, ""] end)

  @doc """
  The form of the fields a person may fill in, for `inputs/1`: what was `typed`, else what `record` holds. Options: `:as` and `:id`, the
  prefix of the names and of the ids; `:error`, the error of a write that was refused, which each field it names then shows.
  """
  @spec form(module(), struct() | nil, map(), keyword()) :: Phoenix.HTML.Form.t()
  def form(resource, record, typed, opts) do
    values = for %{name: name} <- writable(resource), key = Atom.to_string(name), into: %{}, do: {key, Map.get(typed, key, record && Map.get(record, name))}
    to_form(values, as: opts[:as], id: opts[:id], errors: errors(resource, opts[:error]))
  end

  @doc "What `error` says of the fields of `resource`, in the form a `Phoenix.HTML.Form` keeps its errors; `[]` when it is about something else."
  @spec errors(module(), term()) :: keyword()
  def errors(resource, error) do
    names = for %{name: name} <- fields(resource), do: name
    for one <- flat(error), Map.get(one, :field) in names, {name, message, vars} <- List.wrap(said(one)), do: {name, {message, vars}}
  end

  defp flat(%{errors: errors}) when is_list(errors), do: Enum.flat_map(errors, &flat/1)
  defp flat(%{} = error), do: [error]
  defp flat(_none), do: []

  defp said(error), do: if(AshPhoenix.FormData.Error.impl_for(error), do: AshPhoenix.FormData.Error.to_form_error(error), else: {error.field, gettext("is invalid"), []})

  @doc "Whether `resource` has a field a person may fill in."
  @spec asks?(module()) :: boolean()
  def asks?(resource), do: writable(resource) != []

  # ---------------------------------------------------------------------------
  # Components

  attr :resource, :atom, required: true
  attr :record, :any, required: true, doc: "resolved on the acting plane"
  attr :id, :string, default: "more-fields"

  @doc "The section that shows the operator's fields of a record. Nothing when the resource has none."
  def more_fields(assigns) do
    assigns = assign(assigns, :fields, fields(assigns.resource))

    ~H"""
    <section :if={@fields != []} id={@id}>
      <div class="gtitle" style="margin:20px 0 12px"><h3>{gettext("More fields")}</h3></div>
      <dl style="margin:0;font-size:13px">
        <div :for={field <- @fields} style="display:flex;padding:10px 0;border-bottom:1px solid var(--border)">
          <dt style="color:var(--muted);width:160px">{field.label}</dt>
          <dd class={"field-#{field.name}"} style="margin:0">{shown(field, Map.get(@record, field.name))}</dd>
        </div>
      </dl>
    </section>
    """
  end

  defp shown(field, value) do
    case text(field, value) do
      "" -> "—"
      text -> text
    end
  end

  attr :resource, :atom, required: true
  attr :form, Phoenix.HTML.Form, required: true

  @doc "The inputs of the fields a person may fill in, each with the input of its type and its errors."
  def inputs(assigns) do
    assigns = assign(assigns, :fields, for(field <- writable(assigns.resource), do: {field, assigns.form[field.name]}))

    ~H"""
    <%= for {field, input} <- @fields do %>
      <%= if field.type == :address and not opaque(input.value) do %>
        <.address_field field={input} label={label(field)} />
      <% else %>
        <Samen.UI.form_field field={with_text(field, input)} label={label(field)} {kind(field)} />
      <% end %>
    <% end %>
    """
  end

  defp label(%{required: true, label: label}), do: label <> " (required)"
  defp label(%{label: label}), do: label

  defp with_text(_field, %FormField{value: value} = input) when opaque(value), do: input
  defp with_text(field, input), do: %{input | value: input_value(field, input.value)}

  defp kind(%{type: :choice, values: values}), do: select(for value <- values, do: {words(to_string(value)), to_string(value)})
  defp kind(%{type: :priority}), do: select(for value <- Samen.Type.Priority.values(), do: {words(to_string(value)), to_string(value)})
  defp kind(%{type: :boolean}), do: select([{gettext("Yes"), "true"}, {gettext("No"), "false"}])
  defp kind(%{type: :date}), do: %{type: "date"}
  defp kind(%{type: type}) when type in [:number, :percent, :score], do: %{type: "number", step: "any"}
  defp kind(%{type: :url}), do: %{type: "url"}
  defp kind(%{type: :email}), do: %{type: "email"}
  defp kind(%{type: :phone}), do: %{type: "tel"}
  # text: the form in which it is typed
  defp kind(%{type: :money}), do: %{placeholder: "EUR 1200.00"}
  defp kind(%{type: :duration}), do: %{placeholder: "PT1H30M"}
  defp kind(_field), do: %{}

  defp select(options), do: %{type: "select", prompt: "—", options: options}

  attr :field, FormField, required: true
  attr :label, :string, required: true

  defp address_field(assigns) do
    assigns = assign(assigns, parts: address(), value: address(assigns.field.value))

    ~H"""
    <fieldset class={["field", "field-composite", @field.errors != [] && "field-invalid"]} style="border:0;padding:0;margin:0 0 10px">
      <legend class="field-label" style="font-size:12px;font-weight:600">{@label}</legend>
      <input
        :for={{part, name} <- @parts}
        type="text"
        id={"#{@field.id}_#{part}"}
        name={"#{@field.name}[#{part}]"}
        value={@value[part]}
        placeholder={name}
        aria-label={name}
        style="margin-top:4px"
      />
      <p :if={@field.errors != []} class="field-error" style="margin:0;color:var(--bad, #b91c1c);font-size:12px">{address_error(@field.errors)}</p>
    </fieldset>
    """
  end

  # text: the first one is the message of Ash, not the page
  defp address_error(errors), do: if(Enum.any?(errors, &match?({"is required", _}, &1)), do: gettext("is required"), else: gettext("is not a valid address"))
end
