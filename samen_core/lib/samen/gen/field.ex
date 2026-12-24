defmodule Samen.Gen.Field do
  @moduledoc """
  The engine of `mix samen.gen.field`: one new field on a resource that `mix samen.gen.resource` made.

  `plan!/3` reads the app, computes every edit (`Samen.Gen.FieldEdit`) and parses the results; it writes nothing, and raises
  when one file does not have the generated shape. `write!/1` then writes all of them.
  """

  alias Samen.Gen.{AppSource, FieldEdit, FieldFiles, FieldSpec, Post}

  @type plan :: %{files: [{String.t(), String.t()}], field: FieldSpec.t(), resource: AppSource.resource(), notes: [String.t()]}

  @doc """
  Every file of the change, as `{path relative to the app, content}`. Options:

    * `:live` — `false` leaves the screens alone;
    * `:rows` — `(table -> {:ok, boolean} | {:error, reason})`, whether the table has rows; asked only for a required field
      without a default.
  """
  @spec plan!(String.t(), String.t(), FieldSpec.t(), keyword()) :: plan()
  def plan!(app_dir, name, %FieldSpec{} = field, opts) do
    {app_module, otp_app} = Post.read_app_identity!(app_dir)
    resource = AppSource.resource!(app_dir, app_module, name)
    [field] = FieldFiles.resolve_refs!([field], app_dir, app_module, resource.scope)
    source = File.read!(resource.file)

    check_description!(field)
    check_new!(field, resource, source)
    check_tenant_shape!(resource, source)
    check_required!(field, resource, app_dir, opts)

    spec = Map.merge(resource, %{app_dir: app_dir, app_module: app_module, otp_app: otp_app, resource_module: resource.module})
    {screens, notes} = screens(spec, app_dir, Keyword.get(opts, :live, true))

    edits =
      [{Path.relative_to(resource.file, app_dir), &FieldEdit.resource(&1, field, resource.abbrev)}] ++
        Enum.map(screens, fn {rel, edit} -> {rel, &edit.(&1, field)} end)

    files =
      Enum.map(edits, fn {rel, edit} -> {rel, edit!(rel, File.read!(Path.join(app_dir, rel)), edit, field)} end) ++
        new_files(spec, field, app_dir, screens != [])

    for {rel, content} <- files, do: parse!(rel, content)
    %{files: files, field: field, resource: resource, notes: notes}
  end

  @doc "Write every file of the plan."
  @spec write!(String.t(), plan()) :: :ok
  def write!(app_dir, %{files: files}) do
    for {rel, content} <- files do
      path = Path.join(app_dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    :ok
  end

  # --- the checks ---------------------------------------------------------------------------------------------------

  defp check_description!(field) do
    case FieldSpec.description_problems(field) do
      [] -> :ok
      problems -> raise ArgumentError, "--description #{Enum.join(problems, "; ")} (the rules of `mix samen.verify.catalog_meaning`)"
    end
  end

  defp check_new!(field, resource, source) do
    for name <- Enum.uniq([field.name, FieldSpec.attribute(field)]),
        source =~ ~r/^\s*(attribute|pii_attribute|belongs_to|has_one|has_many|many_to_many|calculate|count|sum|first|exists)[ (]:#{name}\b/m do
      raise ArgumentError, "#{resource.module} has a #{name} already"
    end

    :ok
  end

  defp check_tenant_shape!(resource, source) do
    unless source =~ "authorize_if(Samen.Policy.OrgScope)" and source =~ "authorizers: [Ash.Policy.Authorizer]" do
      raise ArgumentError, "#{resource.module} is not a resource as `mix samen.gen.resource` makes it (its reads are not scoped with Samen.Policy.OrgScope). Add the field by hand."
    end

    :ok
  end

  # Entries that exist have no value for a required field, and tests that exist make entries without one.
  defp check_required!(%{required?: true, default: nil} = field, resource, app_dir, opts) do
    if field.type == "ref" and field.ref.module == resource.module,
      do: raise(ArgumentError, "#{field.name} cannot be required: the first #{resource.resource} would need another one to point at")

    case opts[:rows].(resource.table) do
      {:ok, false} ->
        :ok

      {:ok, true} ->
        raise ArgumentError, "#{resource.table} has entries, and they would have no #{field.name}. #{way_out(field)}"

      {:error, reason} ->
        raise ArgumentError, "a required field without a default needs an empty table, and the database could not be asked (#{reason}). #{way_out(field)}"
    end

    for file <- Path.wildcard(Path.join(app_dir, "test/#{stem(resource)}_{policy_matrix,rbac_red_path,vault_routing,live_smoke}_test.exs")),
        not (File.read!(file) =~ "Samen.Factory.attrs(") do
      raise ArgumentError, "#{Path.relative_to(file, app_dir)} makes entries without #{field.name}, and they would be refused. #{way_out(field)}"
    end

    :ok
  end

  defp check_required!(_field, _resource, _app_dir, _opts), do: :ok

  defp way_out(field) do
    if field.type in FieldSpec.defaultable() and not field.vault?,
      do: "Give it a default (`:default=X`), or leave out `:required`.",
      else: "Leave out `:required`."
  end

  # --- the files ----------------------------------------------------------------------------------------------------

  defp screens(_spec, _app_dir, false), do: {[], ["The screens were left alone (--no-live)."]}

  defp screens(spec, app_dir, true) do
    dir = "lib/#{spec.otp_app}_web/#{Macro.underscore(spec.scope)}/#{Macro.underscore(spec.resource)}"
    all = [{"#{dir}_index_live.ex", &FieldEdit.index/2}, {"#{dir}_show_live.ex", &FieldEdit.show/2}, {"#{dir}_form_live.ex", &FieldEdit.form/2}]

    case Enum.split_with(all, fn {rel, _} -> File.exists?(Path.join(app_dir, rel)) end) do
      {^all, []} -> {all, []}
      {[], ^all} -> {[], ["#{spec.resource} has no generated screens, so none was changed."]}
      {_, missing} -> raise ArgumentError, "#{Enum.map_join(missing, " and ", &elem(&1, 0))} is not there, though other screens of #{spec.resource} are. Use --no-live to leave the screens alone."
    end
  end

  defp edit!(rel, source, edit, field) do
    edit.(source)
  rescue
    e in FieldEdit.Refused ->
      reraise ArgumentError,
              [message: "#{rel} no longer has the shape the generator writes: #{e.message}. Nothing was changed. Add #{field.name} by hand; `mix samen.gen.resource` in a scratch app shows the lines it needs."],
              __STACKTRACE__
  end

  defp new_files(spec, field, app_dir, screens?) do
    name = "add_#{field.name}_to_#{Macro.underscore(spec.resource)}"

    if Path.wildcard(Path.join(app_dir, "priv/repo/migrations/*_#{name}.exs")) != [],
      do: raise(ArgumentError, "there is a migration #{name} already")

    [
      {"priv/repo/migrations/#{Post.next_migration_ts(app_dir)}_#{name}.exs", migration(spec, field, Macro.camelize(name))},
      {"test/#{stem(spec)}_#{field.name}_field_test.exs", FieldFiles.field_test(spec, [field], screens?: screens?, open?: false)}
    ]
  end

  defp stem(resource), do: "#{Macro.underscore(resource.scope)}_#{Macro.underscore(resource.resource)}"

  defp migration(spec, field, module) do
    column = FieldSpec.column(field, spec.abbrev)
    empty? = field.required? and field.default == nil
    index? = field.type == "ref"

    """
    defmodule #{spec.app_module}.Repo.Migrations.#{module} do
      @moduledoc \"\"\"
      Adds `#{field.name}` to `#{spec.table}` (column `#{column}`) and catalogs it in the same transaction.
      Emitted by `mix samen.gen.field`.
      \"\"\"
      use Samen.Migration, phase: :expand

      @resources [
        #{spec.module}
      ]

      def up do
        expand_setup()
    #{if empty?, do: empty_check(spec, field)}
        alter table(:#{spec.table}) do
          #{FieldEdit.column(field, spec.abbrev, spec.table)}
        end
    #{if index?, do: "\n    create(index(:#{spec.table}, [:#{column}]))\n"}
        catalog_sync(@resources, only: [:#{FieldSpec.attribute(field)}])
      end

      def down do
        catalog_sync_down(@resources, only: [:#{FieldSpec.attribute(field)}])

        alter table(:#{spec.table}) do
          remove(:#{column})
        end
      end
    end
    """
  end

  defp empty_check(spec, field) do
    """

        # `#{field.name}` is required and has no default: entries that exist would have no value for it.
        %{rows: [[entries?]]} = repo().query!("SELECT EXISTS (SELECT 1 FROM #{spec.table})")
        if entries?, do: raise("#{spec.table} has entries, and they would have no #{field.name}. #{way_out(field)}")
    """
  end

  defp parse!(rel, content) do
    case Code.string_to_quoted(content) do
      {:ok, _} -> :ok
      {:error, {_, message, _}} -> raise ArgumentError, "#{rel} would not parse after the change (#{inspect(message)}). Nothing was changed."
    end
  end
end
