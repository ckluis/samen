defmodule Samen.Gen.FieldFiles do
  @moduledoc """
  The files of a resource whose fields are stated on the command line.

  They are the scaffold's own files (`Samen.Gen.PostTemplates`) with the scaffold's `name`, `label`, `status` and vault
  field taken out and the stated fields put in with `Samen.Gen.FieldEdit`. A scaffold line that this module takes out and that
  is no longer there raises, so the two cannot drift apart unnoticed.
  """

  alias Samen.Gen.{AppSource, FieldEdit, FieldSpec}

  @doc "Give each `ref` field the resource it points at, from the source of the app."
  @spec resolve_refs!([FieldSpec.t()], String.t(), String.t(), String.t()) :: [FieldSpec.t()]
  def resolve_refs!(fields, app_dir, app_module, scope) do
    Enum.map(fields, fn
      %{type: "ref"} = f -> %{f | ref: AppSource.resource!(app_dir, app_module, f.target, scope)}
      f -> f
    end)
  end

  @doc "The field that names an entry on the screens: the first `string` that is not in the vault."
  @spec title([FieldSpec.t()]) :: FieldSpec.t() | nil
  def title(fields), do: Enum.find(fields, &(&1.type == "string" and not &1.vault?))

  @doc "One rendered scaffold file, turned into the file for `spec.fields`. `kind` names which file it is."
  @spec fill(atom(), String.t(), map()) :: String.t()
  def fill(:resource, source, spec) do
    source
    |> FieldEdit.replace_lines!("`status`, plain non-PII", "whole vault/mask/reveal", ["and the fields stated on the command line."])
    |> FieldEdit.replace!("the bounded-enum + admin-gated Tier-0 shape), a bounded-enum\n", "the admin-gated Tier-0 shape),\n")
    |> FieldEdit.replace!("admin-gated writes (the doc's bounded-enum + admin-\n  # gated shape — the", "admin-gated writes (the")
    |> FieldEdit.replace_lines!("attribute(:name, :string,", "default(:active)", [])
    |> drop_line_before_end("attributes do")
    |> FieldEdit.drop_block!("pii do")
    |> FieldEdit.drop_block!("action :reveal_#{spec.abbrev}, :map do")
    |> FieldEdit.drop_block!("policy action(:reveal_#{spec.abbrev}) do")
    |> put(spec.fields, &FieldEdit.resource(&1, &2, spec.abbrev))
  end

  def fill(:migration, source, spec) do
    a = spec.abbrev

    source
    |> FieldEdit.replace!(", vault field `pii_#{a}_secret`) and catalogs", ") and catalogs")
    |> FieldEdit.replace_lines!("ADR-036 H7 (T15): the vault column's NAME", "`#{spec.field_type}`.", ["A vault field's column is named `pii_#{a}_<field>` and holds a token."])
    |> FieldEdit.replace_lines!("# 🔒 vault field", "add(:#{a}_status", Enum.map(spec.fields, &FieldEdit.column(&1, a, spec.table)))
    |> then(fn source ->
      case for %{type: "ref"} = f <- spec.fields, do: "create(index(:#{spec.table}, [:#{FieldSpec.column(f, a)}]))" do
        [] -> source
        indexes -> FieldEdit.before!(source, &String.starts_with?(&1, "# ---- ARCH-4"), "the index section", indexes ++ [""])
      end
    end)
  end

  def fill(:policy_matrix, source, spec) do
    changed = Enum.find_value(spec.fields, fn f -> if v = FieldSpec.changed_value(f), do: "#{FieldSpec.attribute(f)}: #{v}" end)

    source
    |> FieldEdit.replace_lines!("attrs: fn org_id ->", "end,", ["attrs: &Samen.Factory.attrs(Resource, &1),"])
    |> FieldEdit.replace!("update: {:update, %{label: \"changed\"}},", "update: {:update, %{#{changed}}},")
    |> FieldEdit.replace!("pii: [:secret],", "pii: #{inspect(vault(spec))},")
  end

  def fill(:rbac, source, _spec), do: FieldEdit.replace_lines!(source, "attrs: fn org_id ->", "end", ["attrs: &Samen.Factory.attrs(Resource, &1)"])

  def fill(:vault_routing, source, spec) do
    vaulted = Enum.filter(spec.fields, & &1.vault?)
    names = Enum.map_join(vaulted, ", ", &"`#{&1.name}`")

    source
    |> FieldEdit.replace!("The scalar\n  🔒 `secret` field lands a", "Each\n  🔒 field (#{names}) lands a")
    |> FieldEdit.replace!("fields: [:secret],", "fields: #{inspect(vault(spec))},")
    |> FieldEdit.replace_lines!("plaintexts: [", "plaintexts: [", ["plaintexts: [#{Enum.map_join(vaulted, ", ", &elem(FieldSpec.sample(&1), 0))}],"])
    |> FieldEdit.replace_lines!("attrs: fn org_id ->", "end", [
      "attrs: &Samen.Factory.attrs(Resource, &1, %{#{Enum.map_join(vaulted, ", ", fn f -> "#{f.name}: #{elem(FieldSpec.sample(f), 0)}" end)}})"
    ])
  end

  # The catalog tests take away the row of one column: that of the first field.
  def fill(kind, source, spec) when kind in [:catalog_parity, :anti_tautology],
    do: String.replace(source, "#{spec.abbrev}_name", FieldSpec.column(hd(spec.fields), spec.abbrev))

  def fill(:index, source, spec) do
    title = title(spec.fields)

    source
    |> FieldEdit.replace_lines!(~s(<th style="width:40%">), ~s(<th style="width:20%">), ["<th>#{FieldEdit.text(source, if(title, do: FieldSpec.label(title), else: "Entry"))}</th>"])
    |> FieldEdit.replace!(~s(<th style="width:16%"><span class="sr-only">), ~s(<th><span class="sr-only">))
    |> FieldEdit.replace!("{r.name}</a>", "{Samen.UI.Value.title(r, #{title_source(title)})}</a>")
    |> FieldEdit.replace_lines!(~s(<td style="color:var(--muted\)">{r.label), "<td><.pill variant={status_variant(r.status)}>", [])
    |> FieldEdit.replace_lines!("<.form_field field={f[:name]}", "<.form_field field={f[:secret]}", [])
    |> FieldEdit.replace_lines!("defp status_label(:active)", "defp status_variant(_)", [])
    |> tidy_end()
    # The title field is the list's first column already.
    |> put(spec.fields, fn source, f -> if f == title, do: FieldEdit.new_form(source, f), else: FieldEdit.index(source, f) end)
  end

  def fill(:show, source, spec) do
    source
    |> FieldEdit.replace!("The 🔒 vault field (`secret`) is rendered", "A 🔒 vault field is rendered")
    |> FieldEdit.replace!(~s{@record && @record.name || gettext("#{spec.resource}")}, ~s[if(@record, do: Samen.UI.Value.title(@record, #{title_source(title(spec.fields))}), else: gettext("#{spec.resource}"))])
    |> FieldEdit.replace_lines!("# Read ONE record on the tenant plane", "# template renders", [
      "# Read ONE record on the tenant plane. The read's `Samen.Api.PiiResolution` preparation resolves a 🔒 vault field per",
      "# plane, so the template renders the resolved value (never hand-masked, never a `vt_*` token)."
    ])
    |> FieldEdit.replace_lines!("|> Ash.Query.ensure_selected([:secret])", "|> Ash.Query.ensure_selected([:secret])", [])
    |> rows_out()
    |> FieldEdit.replace_lines!("defp status_label(:active)", "defp render_secret(v), do: inspect(v)", [])
    |> tidy_end()
    |> put(spec.fields, &FieldEdit.show/2)
  end

  def fill(:form, source, spec) do
    source
    |> FieldEdit.replace!("The 🔒 `secret` field rides", "A 🔒 vault field rides")
    |> FieldEdit.replace_lines!("# Read ONE record on the tenant plane", "# `••••` on the operator plane", [
      "# Read ONE record on the tenant plane; a 🔒 vault field arrives resolved per plane (the kit's masked branch keeps it",
      "# read-only `••••` on the operator plane)."
    ])
    |> FieldEdit.replace_lines!("|> Ash.Query.ensure_selected([:secret])", "|> Ash.Query.ensure_selected([:secret])", [])
    |> FieldEdit.replace_lines!("<.form_field field={f[:name]}", "<.form_field field={f[:secret]}", [])
    |> put(spec.fields, &FieldEdit.form/2)
  end

  @doc "The test of the stated fields. `screens?`: also on the list, page and form; `open?`: also the open-screen proofs."
  @spec field_test(map(), [FieldSpec.t()], keyword()) :: String.t()
  def field_test(spec, fields, opts) do
    values = fields |> Enum.reject(&(&1.type == "ref")) |> Enum.map(&{&1, FieldSpec.sample(&1)})
    refs = for %{type: "ref"} = f <- fields, do: f
    web = "#{spec.app_module}Web.#{spec.scope}.#{spec.resource}"
    module = if opts[:open?], do: "Fields", else: Macro.camelize(hd(fields).name) <> "Field"

    """
    defmodule #{spec.resource_module}#{module}Test do
      @moduledoc \"\"\"
      The fields of #{spec.resource_module} that `#{if opts[:open?], do: "mix samen.gen.resource", else: "mix samen.gen.field"}` was given: #{Enum.map_join(fields, ", ", &"`#{&1.name}`")}.
      Stored and read back, required where stated, masked per plane where the vault holds them#{if opts[:screens?], do: ", and on the list, the page and the form"}.
      \"\"\"
      use #{spec.app_module}.DataCase, async: false
      use Samen.RedPath, repo: #{spec.app_module}.Repo
    #{if opts[:screens?], do: "\n  import Samen.Web.GeneratedScreens\n"}
      field_round_trip(
        resource: #{spec.resource_module},
        org: #{identity(spec)}.Org,
        values: %{
          #{pairs(values, fn {f, {given, _}} -> "#{f.name}: #{given}" end)}
        },
        refs: #{refs(refs)},
        required: #{inspect(for f <- fields, f.required?, do: String.to_atom(FieldSpec.attribute(f)))},
        vault: #{inspect(for f <- fields, f.vault?, do: String.to_atom(f.name))}
      )
    #{if opts[:screens?], do: screens(spec, fields, values, refs, web)}#{if opts[:screens?] && opts[:open?], do: open_screens(spec, web)}end
    """
  end

  defp identity(spec), do: AppSource.identity(spec.app_dir, spec.app_module) || "#{spec.app_module}.Operator"

  defp screens(spec, fields, values, refs, web) do
    listed = for f <- fields, f.type not in ["text", "ref"], not f.vault?, do: String.to_atom(f.name)

    """

      field_screens(
        resource: #{spec.resource_module},
        index: #{web}IndexLive,
        show: #{web}ShowLive,
        form: #{web}FormLive,
        values: %{
          #{pairs(values, fn {f, {given, _}} -> "#{f.name}: #{given}" end)}
        },
        refs: #{refs(refs)},
        ref_titles: #{inspect(for f <- refs, do: {String.to_atom(FieldSpec.attribute(f)), f.ref.title && String.to_atom(f.ref.title)})},
        shown: %{
          #{pairs(values, fn {f, {_, shown}} -> "#{f.name}: #{inspect(shown)}" end)}
        },
        listed: #{inspect(listed, limit: :infinity)}
      )
    """
  end

  defp open_screens(spec, web) do
    """

      open_screens(
        resource: #{spec.resource_module},
        index: #{web}IndexLive,
        form: #{web}FormLive,
        otp_app: :#{spec.otp_app},
        user: #{identity(spec)}.User,
        membership: #{identity(spec)}.Membership
      )
    """
  end

  defp pairs(items, line), do: Enum.map_join(items, ",\n      ", line)
  defp refs(refs), do: "[" <> Enum.map_join(refs, ", ", &"#{FieldSpec.attribute(&1)}: #{&1.ref.module}") <> "]"

  defp vault(spec), do: for(f <- spec.fields, f.vault?, do: String.to_atom(f.name))
  defp title_source(nil), do: "nil"
  defp title_source(f), do: ":#{f.name}"

  defp put(source, fields, edit), do: Enum.reduce(fields, source, &edit.(&2, &1))

  defp rows_out(source) do
    [head, rest] = String.split(source, ~s(<table style="width:100%;font-size:13px;border-collapse:collapse">\n), parts: 2)
    [_rows, tail] = String.split(rest, ~r/\n(?=\s*<\/table>)/, parts: 2)
    head <> ~s(<table style="width:100%;font-size:13px;border-collapse:collapse">\n) <> tail
  end

  # `replace_lines!` leaves what surrounded the lines; a source ends in one `end` and no blank line before it.
  defp tidy_end(source), do: String.replace(source, ~r/\n(\s*\n)+end\s*\z/, "\nend\n")

  defp drop_line_before_end(source, opener) do
    lines = String.split(source, "\n")
    i = Enum.find_index(lines, &(String.trim(&1) == opener))
    # The `end` of the scaffold's last attribute, whose other lines are gone.
    (Enum.take(lines, i + 1) ++ Enum.drop(lines, i + 2)) |> Enum.join("\n")
  end
end
