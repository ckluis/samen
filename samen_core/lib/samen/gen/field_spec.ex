defmodule Samen.Gen.FieldSpec do
  @moduledoc """
  One field as a person states it on the command line of `mix samen.gen.resource` and `mix samen.gen.field`:

      name:type[:values|:Target][:required][:vault][:clear][:default=X]

      number:string:required   amount:money   due_on:date   status:enum:draft,sent,paid:default=draft
      client:ref:Client        contact_email:email:vault    salary:money:clear

  `parse!/1` reads it and refuses what it cannot build. The rules for personal data:

    * `:vault` keeps the value in the vault and the column holds a token (`string`, `text`, `url`, `email`, `phone`, `date`,
      `integer`: the types the vault returns in a form that can be saved again);
    * an `email` or a `phone` is personal data by type and must say `:vault`;
    * a name that `Samen.PiiClassify.identifier_name?/1` knows, the rule of `mix samen.verify.pii_classify`, is refused in
      clear. For a type the gate does not judge by name (`salary:money`) the person may say `:clear`.
  """

  @enforce_keys [:name, :type]
  defstruct [:name, :type, :default, :description, values: [], target: nil, ref: nil, required?: false, vault?: false, clear?: false]

  @type t :: %__MODULE__{
          name: String.t(),
          type: String.t(),
          default: String.t() | nil,
          description: String.t() | nil,
          values: [String.t()],
          target: String.t() | nil,
          ref: %{module: String.t(), table: String.t(), abbrev: String.t(), title: String.t() | nil} | nil,
          required?: boolean(),
          vault?: boolean(),
          clear?: boolean()
        }

  # type => {the Ash type as source, the column type, what the catalog says a value is}
  @types %{
    "string" => {":string", ":text", "a line of free text"},
    "text" => {":string", ":text", "free text of any length"},
    "url" => {"Samen.Type.URL", ":text", "a web address"},
    "email" => {"Samen.Type.EmailAddress", ":text", "an e-mail address"},
    "phone" => {"Samen.Type.PhoneNumber", ":text", "a telephone number"},
    "integer" => {":integer", ":bigint", "a whole number"},
    "decimal" => {":decimal", ":decimal", "a decimal number"},
    "percent" => {"Samen.Type.Percent", ":decimal", "a percentage from 0 to 100"},
    "score" => {"Samen.Type.Score", ":decimal", "points from 0 to 100"},
    "duration" => {"Samen.Type.Duration", ":integer", "a length of time"},
    "money" => {"Samen.Type.Money", ":money_with_currency", "an amount with its currency"},
    "boolean" => {":boolean", ":boolean", "yes or no"},
    "enum" => {":atom", ":text", "one of a fixed list"},
    "priority" => {"Samen.Type.Priority", ":integer", "low, normal, high or urgent"},
    "date" => {":date", ":date", "a calendar date"},
    "datetime" => {":utc_datetime", ":utc_datetime", "a moment in UTC"},
    "ref" => {":uuid", ":uuid", "a link to another entry"}
  }
  @order ~w(string text url email phone integer decimal percent score duration money boolean enum priority date datetime ref)
  @vaultable ~w(string text url email phone date integer)
  @always_personal ~w(email phone)
  @judged_by_name ~w(string text date)
  @defaultable ~w(string integer decimal boolean enum priority)

  # Attributes every resource has, and names Elixir or the generated code cannot use as a field.
  @reserved ~w(id org_id inserted_at updated_at archived_at custom calculations aggregates true false nil and or not in when do end fn after catch else rescue)

  @doc "The types a field can have, in the order the help lists them."
  @spec types() :: [String.t()]
  def types, do: @order

  @doc "The types that can have a default."
  @spec defaultable() :: [String.t()]
  def defaultable, do: @defaultable

  @doc "Read one spec. Raises `ArgumentError` with the reason and what to write instead."
  @spec parse!(String.t()) :: t()
  def parse!(spec) when is_binary(spec) do
    case String.split(spec, ":") do
      [name, type | rest] when type != "" ->
        check_name!(spec, name)
        if type == "ref" and (name <> "_id") in @reserved, do: refuse!(spec, taken(name <> "_id"))
        unless is_map_key(@types, type), do: refuse!(spec, unknown_type(type))
        {arg, modifiers} = argument!(spec, type, rest)

        %__MODULE__{name: name, type: type}
        |> struct!(arg)
        |> modifiers!(spec, modifiers)
        |> check_personal!(spec)
        |> check_default!(spec)

      _ ->
        refuse!(spec, "a field is `name:type`, for example `due_on:date`")
    end
  end

  @doc "Read all specs of a resource; a name may appear once."
  @spec parse_all!([String.t()]) :: [t()]
  def parse_all!(specs) do
    fields = Enum.map(specs, &parse!/1)
    # A reference takes two names: `client` and `client_id`.
    names = Enum.flat_map(fields, &Enum.uniq([&1.name, attribute(&1)]))

    case names -- Enum.uniq(names) do
      [] -> fields
      [twice | _] -> raise ArgumentError, "the field #{twice} is stated twice"
    end
  end

  @doc """
  Replace the generated descriptions with the person's own, each given as `field=text`. A text for a field that is not
  stated raises.
  """
  @spec describe!([t()], [String.t()]) :: [t()]
  def describe!(fields, texts) do
    Enum.reduce(texts, fields, fn text, fields ->
      with [name, description] <- String.split(text, "=", parts: 2),
           i when is_integer(i) <- Enum.find_index(fields, &(&1.name == name)) do
        List.update_at(fields, i, &%{&1 | description: String.trim(description)})
      else
        _ -> raise ArgumentError, "--describe #{inspect(text)}: write `field=text` for one of the stated fields"
      end
    end)
  end

  @doc "What to tell the person about the fields that hold free text in clear; `nil` when there is none."
  @spec clear_text_note([t()]) :: String.t() | nil
  def clear_text_note(fields) do
    case for f <- fields, f.type in ~w(string text), not f.vault?, do: f.name do
      [] -> nil
      names -> "Stored as clear text: #{Enum.join(names, ", ")}. If people will write personal data there, state the field with `:vault`."
    end
  end

  @doc "The attribute that holds the value: the name, or `<name>_id` for a reference."
  @spec attribute(t()) :: String.t()
  def attribute(%__MODULE__{type: "ref", name: name}), do: name <> "_id"
  def attribute(%__MODULE__{name: name}), do: name

  @doc "The column in the table. A vault field carries the `pii_` prefix that `Samen.Transformers.MaterializePii` gives it."
  @spec column(t(), String.t()) :: String.t()
  def column(%__MODULE__{vault?: true} = f, abbrev), do: "pii_#{abbrev}_#{f.name}"
  def column(%__MODULE__{} = f, abbrev), do: "#{abbrev}_#{attribute(f)}"

  @doc "The Ash type, as source text."
  @spec ash_type(t()) :: String.t()
  def ash_type(%__MODULE__{type: type}), do: elem(@types[type], 0)

  @doc "The type of the column: a token is text whatever the field's type is."
  @spec column_type(t()) :: String.t()
  def column_type(%__MODULE__{vault?: true}), do: ":text"
  def column_type(%__MODULE__{type: type}), do: elem(@types[type], 1)

  @doc "What a person reads: `due_on` is `Due on`."
  @spec label(t()) :: String.t()
  def label(%__MODULE__{name: name}), do: Samen.Catalog.Meaning.humanize(name)

  @doc "The catalog description: the person's own, or what the type and the rules of the field say."
  @spec description(t()) :: String.t()
  def description(%__MODULE__{description: text}) when is_binary(text), do: text

  def description(%__MODULE__{} = f) do
    what =
      case f do
        %{type: "enum"} -> "one of #{Enum.join(f.values, ", ")}"
        %{type: "ref"} -> "a link to one #{f.target} of the same organization"
        _ -> elem(@types[f.type], 2)
      end

    rule = if f.required?, do: "required", else: "optional"
    default = if f.default, do: ", #{f.default} unless set", else: ""
    vault = if f.vault?, do: " Kept in the vault and masked outside the owning organization.", else: ""
    "#{label(f)}: #{what}; #{rule}#{default}.#{vault}"
  end

  @doc "The problems of the description under the rules of `mix samen.verify.catalog_meaning`."
  @spec description_problems(t()) :: [String.t()]
  def description_problems(%__MODULE__{} = f), do: Samen.CatalogMeaning.description_problems(description(f), [attribute(f), label(f)])

  @doc "The default as source text (`nil` when there is none), for the attribute and for the column."
  @spec default_source(t(), :attribute | :column) :: String.t() | nil
  def default_source(%__MODULE__{default: nil}, _where), do: nil
  def default_source(%__MODULE__{type: t, default: d}, :attribute) when t in ~w(enum priority), do: ":#{d}"
  def default_source(%__MODULE__{type: "priority", default: d}, :column), do: d |> String.to_existing_atom() |> Samen.Type.Priority.rank() |> to_string()
  def default_source(%__MODULE__{type: t, default: d}, _where) when t in ~w(integer boolean), do: d
  def default_source(%__MODULE__{type: "decimal", default: d}, :attribute), do: "Decimal.new(#{inspect(d)})"
  def default_source(%__MODULE__{type: "decimal", default: d}, :column), do: "fragment(#{inspect(d)})"
  def default_source(%__MODULE__{default: d}, _where), do: inspect(d)

  @doc """
  A value to store in a test, as source text, and the text a screen shows for it. The value of a vault field differs from
  that of every other field: a test looks for it where it must not be.
  """
  @spec sample(t()) :: {String.t(), String.t()}
  def sample(%__MODULE__{vault?: true, type: "date"}), do: {~s("1987-03-21"), "1987-03-21"}
  def sample(%__MODULE__{vault?: true, type: "integer"}), do: {~s("736455918273"), "736455918273"}

  def sample(%__MODULE__{type: type} = f) do
    case type do
      t when t in ~w(string text) -> {inspect("Sample #{f.name} text"), "Sample #{f.name} text"}
      "url" -> {~s("https://example.test/#{f.name}/page"), "https://example.test/#{f.name}/page"}
      "email" -> {~s("to-#{f.name}@example.test"), "to-#{f.name}@example.test"}
      "phone" -> {~s("+15550100100"), "+15550100100"}
      "integer" -> {~s("918273645"), "918273645"}
      "decimal" -> {~s("8123.75"), "8123.75"}
      "percent" -> {~s("42.5"), "42.50%"}
      "score" -> {~s("87"), "87"}
      "duration" -> {~s("PT1H30M"), "1h 30m"}
      "money" -> {~s("USD 512.34"), "$512.34"}
      "boolean" -> {~s("true"), "Yes"}
      "enum" -> {inspect(List.last(f.values)), Samen.Catalog.Meaning.humanize(List.last(f.values))}
      "priority" -> {~s("high"), "High"}
      "date" -> {~s("2031-04-17"), "2031-04-17"}
      "datetime" -> {~s("2031-04-17T09:30"), "2031-04-17 09:30 UTC"}
    end
  end

  @doc "A second value, equal to what a read returns: the update of the generated policy test. `nil` when the type has none."
  @spec changed_value(t()) :: String.t() | nil
  def changed_value(%__MODULE__{vault?: true}), do: nil

  def changed_value(%__MODULE__{type: type} = f) do
    case type do
      t when t in ~w(string text) -> ~s("changed")
      "url" -> ~s("https://example.test/changed")
      "integer" -> "8"
      "boolean" -> "true"
      "enum" -> ":" <> hd(f.values)
      "priority" -> ":urgent"
      "date" -> "~D[2032-05-18]"
      _ -> nil
    end
  end

  # --- reading ------------------------------------------------------------------------------------------------------

  defp check_name!(spec, name) do
    cond do
      not Regex.match?(~r/\A[a-z][a-z0-9_]{0,39}\z/, name) or String.ends_with?(name, "_") ->
        refuse!(spec, "a field name is lower case letters, digits and underscores, at most 40, for example `due_on`")

      name in @reserved ->
        refuse!(spec, taken(name))

      true ->
        :ok
    end
  end

  defp taken(name), do: "`#{name}` is taken by the framework or by Elixir; choose another name"

  defp unknown_type("address"),
    do: "an address is several values: state its parts (`street:string:vault city:string`)"

  defp unknown_type(type), do: "there is no type `#{type}`. The types: #{Enum.join(@order, ", ")}"

  defp argument!(spec, "enum", [values | rest]) do
    values = String.split(values, ",")

    unless length(values) > 1 and values == Enum.uniq(values) and Enum.all?(values, &enum_value?/1),
      do: refuse!(spec, "an enum needs two or more different values in lower case, for example `status:enum:draft,sent,paid`")

    {[values: values], rest}
  end

  defp argument!(spec, "enum", []), do: argument!(spec, "enum", [""])

  defp argument!(spec, "ref", rest) do
    case rest do
      [target | rest] ->
        unless Regex.match?(~r/\A[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)?\z/, target), do: argument!(spec, "ref", [])
        {[target: target], rest}

      [] ->
        refuse!(spec, "a ref needs the resource it points at, for example `client:ref:Client` or `client:ref:Crm.Client`")
    end
  end

  defp argument!(_spec, _type, rest), do: {[], rest}

  defp enum_value?(value), do: Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, value) and value not in ~w(nil true false)

  defp modifiers!(field, spec, modifiers) do
    Enum.reduce(modifiers, field, fn
      "required", f -> %{f | required?: true}
      "vault", f -> %{f | vault?: true}
      "clear", f -> %{f | clear?: true}
      "default=" <> value, f -> %{f | default: value}
      other, _ -> refuse!(spec, "`#{other}` is not one of required, vault, clear, default=<value>")
    end)
  end

  defp check_personal!(%{vault?: true, clear?: true}, spec), do: refuse!(spec, "a field is in the vault or in clear, not both")

  defp check_personal!(%{vault?: true, type: type} = f, spec) do
    if type not in @vaultable, do: refuse!(spec, "the vault holds #{Enum.join(@vaultable, ", ")}, not #{type}")
    if f.default, do: refuse!(spec, "a vault field has no default: the same personal value for every entry is not personal data")
    f
  end

  defp check_personal!(%{type: type} = f, spec) when type in @always_personal,
    do: refuse!(spec, "#{article(type)} is personal data. Write `#{f.name}:#{type}:vault`")

  defp check_personal!(%{type: "ref"} = f, _spec), do: f

  defp check_personal!(f, spec) do
    personal? = Samen.PiiClassify.identifier_name?(f.name)

    cond do
      personal? and f.type in @judged_by_name ->
        refuse!(spec, "#{looks_personal(f)}. Write `#{f.name}:#{f.type}:vault`; the gate refuses it in clear")

      personal? and not f.clear? ->
        vault = if f.type in @vaultable, do: "`#{f.name}:#{f.type}:vault` to keep it in the vault, or ", else: ""
        refuse!(spec, "#{looks_personal(f)}. Write #{vault}`:clear` at the end if it is not")

      true ->
        f
    end
  end

  defp looks_personal(f), do: "`#{f.name}` looks like personal data (the rule of `mix samen.verify.pii_classify`)"
  defp article(type), do: if(type == "email", do: "an e-mail address", else: "a telephone number")

  defp check_default!(%{default: nil} = f, _spec), do: f

  defp check_default!(%{type: type, default: default} = f, spec) do
    if type not in @defaultable, do: refuse!(spec, "a default works for #{Enum.join(@defaultable, ", ")}, not #{type}")

    ok? =
      case type do
        "string" -> String.trim(default) != "" and String.printable?(default)
        "integer" -> Regex.match?(~r/\A-?(0|[1-9]\d{0,17})\z/, default)
        "decimal" -> Regex.match?(~r/\A-?\d{1,30}(\.\d{1,30})?\z/, default)
        "boolean" -> default in ~w(true false)
        "enum" -> default in f.values
        "priority" -> default in Enum.map(Samen.Type.Priority.values(), &to_string/1)
      end

    if ok?, do: f, else: refuse!(spec, "`#{default}` is not a value of #{type}")
  end

  @spec refuse!(String.t(), String.t()) :: no_return()
  defp refuse!(spec, why), do: raise(ArgumentError, "the field `#{spec}`: #{why}")
end
