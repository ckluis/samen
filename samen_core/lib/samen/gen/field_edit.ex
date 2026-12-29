defmodule Samen.Gen.FieldEdit do
  @moduledoc """
  Writes one `Samen.Gen.FieldSpec` into the files of a generated resource. `mix samen.gen.field` applies these functions to
  the files of an app; `mix samen.gen.resource` with field specs applies the same ones to files that hold no field yet, so
  both write the same code.

  Every function takes a file's source and returns the new source. Each looks for one line of the generated shape and
  compares lines without their indentation. When a line is absent, or there more than once, the function raises `Refused`
  naming what it looked for: a file that was changed by hand is never edited by guess.
  """

  alias Samen.Gen.FieldSpec

  defmodule Refused do
    @moduledoc "A file does not have the shape the generator writes, so it is left alone."
    defexception [:message]
  end

  @submit ~s(<.button variant="primary" type="submit">)
  @delete ~s(phx-click="delete" phx-value-id={r.id})
  @records "read_records(scope, show_archived)"
  @choices "defp assign_choices(socket, scope) do"

  # --- the resource -------------------------------------------------------------------------------------------------

  @doc "The attribute (or relationship), and what goes with it: the vault block, the organisation check, the required check."
  @spec resource(String.t(), FieldSpec.t(), String.t()) :: String.t()
  def resource(source, %FieldSpec{vault?: true} = f, abbrev) do
    source
    |> expect!("prepare(Samen.Api.PiiResolution)")
    |> vault_block(f, abbrev)
    |> before_end!("pii do", vault_attribute(f), "reveal(")
    |> required_vault(f)
  end

  def resource(source, %FieldSpec{type: "ref"} = f, _abbrev) do
    source
    |> ensure_block("relationships do")
    |> before_end!("relationships do", [
      "belongs_to :#{f.name}, #{f.ref.module} do",
      "  public?(true)",
      "  attribute_type(:uuid)",
      "  attribute_public?(true)",
      "  allow_nil?(#{not f.required?})",
      "  description(#{literal(FieldSpec.description(f))})",
      "end"
    ])
    |> ensure_block("changes do")
    |> before_end!("changes do", ["change({Samen.Policy.SameOrgFk, relationships: [:#{f.name}]})"])
  end

  def resource(source, f, _abbrev) do
    default = FieldSpec.default_source(f, :attribute)

    before_end!(
      source,
      "attributes do",
      ["attribute :#{f.name}, #{FieldSpec.ash_type(f)} do", "  public?(true)"] ++
        if(f.required?, do: ["  allow_nil?(false)"], else: []) ++
        if(f.type == "enum", do: ["  constraints(one_of: [#{Enum.map_join(f.values, ", ", &":#{&1}")}])"], else: []) ++
        if(default, do: ["  default(#{default})"], else: []) ++
        ["  description(#{literal(FieldSpec.description(f))})", "end"]
    )
  end

  defp vault_attribute(f) do
    [
      "pii_attribute(:#{f.name}, #{FieldSpec.ash_type(f)},",
      "  vault: :pii_sensitive,",
      "  description: #{literal(FieldSpec.description(f))}",
      ")"
    ]
  end

  # The first vault field of a resource brings the block, and the one reveal action a grant is checked against.
  defp vault_block(source, f, abbrev) do
    if count(source, &(&1 == "pii do")) > 0 do
      expect!(source, "vault(:pii_sensitive)")
    else
      source
      |> after_end!("attributes do", ["", "pii do", "  vault(:pii_sensitive)", "  reveal(:reveal_#{abbrev})", "end"])
      |> before_end!("actions do", [
        "",
        "action :reveal_#{abbrev}, :map do",
        "  argument(:subject_id, :string, allow_nil?: false)",
        "  run({Samen.Reveal.GrantProbe, label: :#{f.name}})",
        "end"
      ])
      |> before_end!("policies do", ["", "policy action(:reveal_#{abbrev}) do", "  forbid_unless({Samen.Policy.RoleAtLeast, role: :member})", "  authorize_if(actor_present())", "end"])
    end
  end

  defp required_vault(source, %{required?: false}), do: source

  defp required_vault(source, f) do
    source
    |> ensure_block("validations do")
    |> before_end!("validations do", [
      "validate(present(:#{f.name}), on: [:create])",
      "validate(present(:#{f.name}), on: [:update], where: [changing(:#{f.name})])"
    ])
  end

  # A section the resource does not have yet goes after its attributes.
  defp ensure_block(source, opener) do
    if count(source, &(&1 == opener)) > 0, do: source, else: after_end!(source, "attributes do", ["", opener, "end"])
  end

  # --- the migration ------------------------------------------------------------------------------------------------

  @doc "The `add(…)` of the column, for a `create table` or an `alter table`."
  @spec column(FieldSpec.t(), String.t(), String.t()) :: String.t()
  def column(%FieldSpec{} = f, abbrev, table) do
    name = FieldSpec.column(f, abbrev)

    type =
      if f.type == "ref",
        do: ~s|references(:#{f.ref.table}, column: :#{f.ref.abbrev}_id, name: "#{table}_#{name}_fkey", type: :uuid, prefix: "public")|,
        else: FieldSpec.column_type(f)

    default = FieldSpec.default_source(f, :column)

    "add(:#{name}, #{type}" <>
      if(default, do: ", default: #{default}", else: "") <>
      if(f.required? and not f.vault?, do: ", null: false", else: "") <> ")"
  end

  # --- the screens --------------------------------------------------------------------------------------------------

  @doc "The list: a column, except for long text and vault values; and the field in the form of a new entry."
  @spec index(String.t(), FieldSpec.t()) :: String.t()
  def index(source, %FieldSpec{} = f) do
    source
    |> index_column(f)
    |> new_form(f)
  end

  @doc "The field in the form of a new entry, which is on the list."
  @spec new_form(String.t(), FieldSpec.t()) :: String.t()
  def new_form(source, f) do
    source
    |> list_choices(f)
    |> form_control(f)
  end

  @new_form "|> assign(new_form: create_form(scope))"
  @opened "new_form: create_form(scope(socket.assigns.org_id, socket.assigns[:samen_principal_ref])))"

  # On the list the form is open or not: what a reference offers is read when it opens, and again when the page loads with it open.
  defp list_choices(source, %{type: "ref"} = f) do
    line = choices_line(f, "")

    if count(source, &(&1 == @choices)) == 1 do
      before_end!(source, @choices, [line])
    else
      source
      |> replace!(@new_form, @new_form <> " |> assign_choices(scope)")
      |> replace!(@opened, @opened <> " |> assign_choices(scope(socket.assigns.org_id, socket.assigns[:samen_principal_ref]))")
      |> before!(&(&1 == "defp create_form(scope) do"), "`defp create_form(scope) do`", [
        "# What a field that points at another entry offers, read while the form for a new entry is open.",
        "defp assign_choices(%{assigns: %{show_new: false}} = socket, _scope), do: socket",
        "",
        @choices,
        "  socket",
        "  " <> line,
        "end",
        ""
      ])
    end
  end

  defp list_choices(source, _f), do: source

  defp choices_line(f, current),
    do: "|> assign(#{FieldSpec.attribute(f)}_choices: Samen.Web.References.options(#{f.ref.module}, #{title(f)}, scope#{current}))"

  defp index_column(source, %{vault?: true}), do: source
  defp index_column(source, %{type: "text"}), do: source

  defp index_column(source, f) do
    source
    |> before!(&String.contains?(&1, ~s(<span class="sr-only">#{text(source, "Actions")}</span></th>)), "the Actions column of the list", ["<th>#{text(source, FieldSpec.label(f))}</th>"])
    |> before!(&(String.starts_with?(&1, "<td>") and String.contains?(&1, @delete)), "the cell with the delete button", ["<td>{#{shown(f, "r")}}</td>"])
    |> load_in_list(f)
  end

  # The records of a list come with what their references point at.
  defp load_in_list(source, %{type: "ref"} = f) do
    loaded = ~r/Samen\.Web\.References\.load\(#{Regex.escape(@records)}, \[([^\]]*)\], scope\)/

    if Regex.match?(loaded, source) do
      Regex.replace(loaded, source, fn _, names -> "Samen.Web.References.load(#{@records}, [#{names}, :#{f.name}], scope)" end)
    else
      replace!(source, "records: #{@records}", "records: Samen.Web.References.load(#{@records}, [:#{f.name}], scope)")
    end
  end

  defp load_in_list(source, _f), do: source

  @doc "The page of one entry: a row, and what the read must bring with it."
  @spec show(String.t(), FieldSpec.t()) :: String.t()
  def show(source, %FieldSpec{} = f) do
    # text: a page of the app gets the sentence, through its own Gettext
    note = if f.vault?, do: ~s( <small style="font-weight:400">#{text(source, "(🔒 PII — resolved per plane)")}</small>), else: ""

    source
    |> select(f)
    |> before!(&(&1 == "</table>"), "the end of the details table", [
      ~s(  <tr style="border-bottom:1px solid var(--border\)">),
      ~s(    <td style="padding:10px 0;color:var(--muted\);width:180px">#{text(source, FieldSpec.label(f))}#{note}</td>),
      ~s(    <td style="padding:10px 0" class="d-#{f.name}">{#{shown(f, "@record")}}</td>),
      "  </tr>"
    ])
  end

  @doc "The form for a new and an existing entry."
  @spec form(String.t(), FieldSpec.t()) :: String.t()
  def form(source, %FieldSpec{} = f) do
    source
    |> then(&if f.vault?, do: select(&1, f), else: &1)
    |> choices(f)
    |> form_control(f)
  end

  @load "|> load_allowed(org_id, id, ref)"

  # What a reference offers is read when the page loads: in the form itself it would be read again at every key typed.
  defp choices(source, %{type: "ref"} = f) do
    line = choices_line(f, ", record && record.#{FieldSpec.attribute(f)}")

    if count(source, &(&1 == @choices)) == 1 do
      before_end!(source, @choices, [line])
    else
      source
      |> replace!(@load, @load <> " |> assign_choices(scope(org_id, ref))")
      |> before!(&(&1 == "defp create_form(scope) do"), "`defp create_form(scope) do`", [
        "# What a field that points at another entry offers, read when the page loads.",
        @choices,
        "  record = socket.assigns.record",
        "",
        "  socket",
        "  " <> line,
        "end",
        ""
      ])
    end
  end

  defp choices(source, _f), do: source

  # A vault field is read only when it is selected; a reference only when it is loaded.
  defp select(source, %{vault?: true} = f), do: read_with(source, "ensure_selected", f)
  defp select(source, %{type: "ref"} = f), do: read_with(source, "load", f)
  defp select(source, _f), do: source

  defp read_with(source, function, f) do
    call = ~r/\|> Ash\.Query\.#{function}\(\[([^\]]*)\]\)/

    case Regex.scan(call, source) do
      [] -> after!(source, &(&1 == "|> Ash.Query.filter(id == ^id)"), "the read of one entry", ["|> Ash.Query.#{function}([:#{f.name}])"])
      [_] -> Regex.replace(call, source, fn _, names -> "|> Ash.Query.#{function}([#{names}, :#{f.name}])" end)
      _ -> refuse!("`Ash.Query.#{function}([…])` once")
    end
  end

  # The control goes above the buttons: before the `<:actions>` line that the submit button follows.
  defp form_control(source, f) do
    lines = String.split(source, "\n")

    at =
      for {[a, b], i} <- lines |> Enum.chunk_every(2, 1, :discard) |> Enum.with_index(),
          String.trim(a) == "<:actions>" and String.contains?(b, @submit),
          do: i

    case at do
      [i] -> insert(lines, i, [control(source, f)])
      _ -> refuse!("one form with a submit button in its `<:actions>`")
    end
  end

  defp control(source, f) do
    note = if f.vault?, do: " (🔒 vault-routed)", else: ""
    ~s(<.form_field field={f[:#{FieldSpec.attribute(f)}]} label=#{attribute(source, FieldSpec.label(f) <> note)}#{input(source, f)} />)
  end

  defp input(source, %{type: type} = f) do
    case type do
      "string" -> ""
      "text" -> ~s( type="textarea" rows="4")
      t when t in ~w(url email date) -> ~s( type="#{t}")
      "phone" -> ~s( type="tel")
      "integer" -> ~s( type="number")
      t when t in ~w(decimal percent score) -> ~s( type="number" step="any")
      "duration" -> " placeholder=" <> attribute(source, "Seconds, or PT1H30M")
      "money" -> " placeholder=" <> attribute(source, "USD 12.34")
      # a screen of an older scaffold reads what the form sent as UTC, and shows it so
      "datetime" -> ~s( type="datetime-local") <> if(source =~ "Samen.UI.Form.params(", do: " in_zone", else: "")
      "boolean" -> choice(source, "[{#{word(source, "Yes")}, \"true\"}, {#{word(source, "No")}, \"false\"}]")
      "enum" -> choice(source, options(source, f.values))
      "priority" -> choice(source, options(source, Enum.map(Samen.Type.Priority.values(), &to_string/1)))
      "ref" -> choice(source, "@#{FieldSpec.attribute(f)}_choices")
    end
  end

  defp choice(source, options), do: ~s( type="select" prompt=#{attribute(source, "Choose")} options={#{options}})
  defp options(source, values), do: "[" <> Enum.map_join(values, ", ", &~s({#{word(source, Samen.Catalog.Meaning.humanize(&1))}, "#{&1}"})) <> "]"

  defp title(f), do: if(f.ref.title, do: ":#{f.ref.title}", else: "nil")

  defp shown(%{type: "percent"} = f, record), do: "Samen.UI.Value.percent(#{record}.#{f.name})"
  defp shown(%{type: "duration"} = f, record), do: "Samen.UI.Value.duration(#{record}.#{f.name})"
  defp shown(%{type: "ref"} = f, record), do: "Samen.UI.Value.title(#{record}.#{f.name}, #{title(f)})"
  defp shown(f, record), do: "Samen.UI.Value.show(#{record}.#{f.name})"

  # --- texts --------------------------------------------------------------------------------------------------------

  @doc "A text between tags, as the file writes its texts: through Gettext when it uses it. A file of an older scaffold does not."
  @spec text(String.t(), String.t()) :: String.t()
  def text(source, text), do: if(gettext?(source), do: "{#{word(source, text)}}", else: text)

  defp attribute(source, text), do: if(gettext?(source), do: "{#{word(source, text)}}", else: literal(text))
  defp word(source, text), do: if(gettext?(source), do: "gettext(#{literal(text)})", else: literal(text))
  defp gettext?(source), do: source =~ ~r/^\s*use Gettext, backend: /m

  # --- lines --------------------------------------------------------------------------------------------------------

  @doc "Insert `new` before the one line that `match?` accepts, with that line's indentation."
  @spec before!(String.t(), (String.t() -> boolean()), String.t(), [String.t()]) :: String.t()
  def before!(source, match?, what, new) do
    lines = String.split(source, "\n")
    insert(lines, find!(lines, match?, what), new)
  end

  defp after!(source, match?, what, new) do
    lines = String.split(source, "\n")
    i = find!(lines, match?, what)
    List.insert_at(lines, i + 1, indented(new, indent(Enum.at(lines, i)))) |> List.flatten() |> Enum.join("\n")
  end

  @doc "Insert `new` at the end of the block that `opener` starts, or before its line that starts with `stop`."
  @spec before_end!(String.t(), String.t(), [String.t()], String.t() | nil) :: String.t()
  def before_end!(source, opener, new, stop \\ nil) do
    lines = String.split(source, "\n")
    {first, last} = block!(lines, opener)
    at = Enum.find(first..last, last, &(stop && String.starts_with?(String.trim(Enum.at(lines, &1)), stop)))
    # A blank line parts two entries of a block, as the scaffold's own have.
    apart? = at > first + 1 and String.trim(Enum.at(lines, at - 1)) != "" and hd(new) != "" and length(new) > 2
    new = if(apart?, do: [""], else: []) ++ new ++ if(at < last, do: [""], else: [])
    lines |> List.insert_at(at, indented(new, indent(Enum.at(lines, first)) <> "  ")) |> List.flatten() |> Enum.join("\n")
  end

  defp after_end!(source, opener, new) do
    lines = String.split(source, "\n")
    {first, last} = block!(lines, opener)
    lines |> List.insert_at(last + 1, indented(new, indent(Enum.at(lines, first)))) |> List.flatten() |> Enum.join("\n")
  end

  @doc "Take the block that `opener` starts out of the source, with the blank line before it."
  @spec drop_block!(String.t(), String.t()) :: String.t()
  def drop_block!(source, opener) do
    lines = String.split(source, "\n")
    {first, last} = block!(lines, opener)
    first = if first > 0 and String.trim(Enum.at(lines, first - 1)) == "", do: first - 1, else: first
    (Enum.take(lines, first) ++ Enum.drop(lines, last + 1)) |> Enum.join("\n")
  end

  @doc "Replace the lines from the one that starts with `from` to the next that starts with `to`, both included."
  @spec replace_lines!(String.t(), String.t(), String.t(), [String.t()]) :: String.t()
  def replace_lines!(source, from, to, new) do
    lines = String.split(source, "\n")
    first = find!(lines, &String.starts_with?(&1, from), "`#{from}`")

    case lines |> Enum.drop(first) |> Enum.find_index(&String.starts_with?(String.trim(&1), to)) do
      nil -> refuse!("`#{to}` after `#{from}`")
      n -> (Enum.take(lines, first) ++ indented(new, indent(Enum.at(lines, first))) ++ Enum.drop(lines, first + n + 1)) |> Enum.join("\n")
    end
  end

  @doc "Replace the text `old`, which must be there once."
  @spec replace!(String.t(), String.t(), String.t()) :: String.t()
  def replace!(source, old, new) do
    case String.split(source, old) do
      [head, tail] -> head <> new <> tail
      _ -> refuse!("`#{old}` once")
    end
  end

  defp expect!(source, line) do
    if count(source, &(&1 == line)) == 1, do: source, else: refuse!("`#{line}` once")
  end

  defp count(source, match?), do: source |> String.split("\n") |> Enum.count(&match?.(String.trim(&1)))

  defp block!(lines, opener) do
    first = find!(lines, &(&1 == opener), "`#{opener}`")
    margin = indent(Enum.at(lines, first))

    case lines |> Enum.drop(first + 1) |> Enum.find_index(&(&1 == margin <> "end")) do
      nil -> refuse!("the `end` of `#{opener}`")
      n -> {first, first + 1 + n}
    end
  end

  defp find!(lines, match?, what) do
    case for({line, i} <- Enum.with_index(lines), match?.(String.trim(line)), do: i) do
      [i] -> i
      [] -> refuse!(what)
      _ -> refuse!("#{what} once")
    end
  end

  defp insert(lines, i, new), do: lines |> List.insert_at(i, indented(new, indent(Enum.at(lines, i)))) |> List.flatten() |> Enum.join("\n")

  defp indented(new, margin), do: Enum.map(new, &if(&1 == "", do: "", else: margin <> &1))
  defp indent(line), do: String.slice(line, 0, byte_size(line) - byte_size(String.trim_leading(line)))

  defp literal(text), do: inspect(text, printable_limit: :infinity)

  @spec refuse!(String.t()) :: no_return()
  defp refuse!(what), do: raise(Refused, message: "it does not have #{what}")
end
