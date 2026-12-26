defmodule Samen.OperatorFields do
  @moduledoc """
  Fields an operator adds to a resource of the framework (ADR-058 §6): declared in config, compiled into the resource, stored
  in columns of their own.

      # config/config.exs
      config :samen_core, :operator_fields, %{
        "Samen.Scopes.Identity.Org" => [
          credit_limit: [type: :money, label: "Credit limit", not_personal: "a commercial term"],
          tax_id: [type: :text, label: "Tax number", vault: :pii_tax_id, written_by: :tenant, required: true]
        ]
      }

  The key is the name of the resource as text, and any `Samen.Resource` can have fields. `credit_limit` becomes the attribute
  `:x_credit_limit`: names that start with `x_` belong to the operator, so an attribute the framework adds later never has the
  same name.

  ## What a declaration says

    * `type:` one of `types/0`. `:choice` is a closed list and takes `values: [:gold, :silver]`.
    * `vault: :pii_…` or `not_personal: "<reason>"`: where the value is kept. One of the two is mandatory. A vaulted field is a
      `pii_attribute` like any other: masked per plane, in the subject's export, unreadable after an erasure. `:email`, `:phone`
      and `:address` are always vaulted; a closed list never is.
    * `label:` what people read. Without it, the name as words.
    * `written_by: :operator | :tenant` who may write it; see below. Without it, `:operator`.
    * `required: true` a person or an API key that creates the record has to fill it in, and neither can empty it; see below.
    * `api: true` the JSON:API serves it, and with it the API's help, MCP and webhooks. Without it, none of them does.

  A declaration that says anything else is a compile error of the resource.

  ## What a field does

  It is optional in the database, and the primary create and update actions accept it. The record screen, the CSV export and
  the pages of the framework show it to whoever may read the record, a vaulted one masked per plane. A resource that holds
  sign-in data takes none (`sign_in?/1`), and one that is written with an upsert, such as the run of a workflow, no vaulted one.

  ## Who writes it

  An organisation's own people may update many of its records, the organisation itself included. So a field says who writes it:

    * `:operator` (the default): the app's own code, and a console that checked the operator's write role and says so with
      `context: %{samen_operator_write: true}`. A write by anybody else that sets the field is refused as a whole
      (`Samen.Policy.OperatorFieldRefused`), whatever their role or API key, and no form of theirs has the field. The resource
      must have policies. An operator's console never writes a vaulted value (`Samen.Pii.WriteGuard`); the app's own code does.
    * `:tenant`: whoever the policies of the resource let write the record.

  ## A required field

  Only a `written_by: :tenant` field can be required. The framework inserts records without knowing the field, so the column
  stays nullable and the framework's own writes stay possible. `Samen.OperatorFields.Required` holds the forms, the CSV import
  and every write of an API key to it.

  ## The column

  `mix samen.gen.operator_fields` writes the migration. The column comes before the code that reads it: migrate, then deploy.
  `check/2` compares config, build and database when the app starts and names the field that is missing. The config belongs in
  `config/config.exs`: `config/runtime.exs` is read after the resources are compiled.
  """

  alias Samen.Gen.FieldTypeMenu

  @type field :: %{
          name: atom(),
          declared: atom(),
          type: atom(),
          label: String.t(),
          vault: atom() | nil,
          not_personal: String.t() | nil,
          values: [atom()] | nil,
          written_by: :operator | :tenant,
          required: boolean(),
          api: boolean()
        }

  @type column :: %{field: field(), table: String.t(), column: String.t(), storage: atom(), catalog_type: String.t()}

  @prefix "x_"
  @plain %{
    string: Ash.Type.String,
    text: Ash.Type.String,
    number: Ash.Type.Decimal,
    date: Ash.Type.Date,
    boolean: Ash.Type.Boolean,
    choice: Ash.Type.Atom
  }
  @menu Map.new(FieldTypeMenu.menu() -- ["string"], &{String.to_atom(&1), Module.concat([FieldTypeMenu.ash_type(&1)])})
  @types Map.merge(@menu, @plain)
  @always_vaulted [:email, :phone, :address]
  @options [:type, :label, :vault, :not_personal, :values, :written_by, :required, :api]
  @writers [:operator, :tenant]
  @guide "docs/upgrade/from-v0.1.0.md step D32"

  # ---------------------------------------------------------------------------
  # The declaration

  @doc "The types a field can have."
  @spec types() :: [atom()]
  def types, do: @types |> Map.keys() |> Enum.sort()

  @doc "The Ash type of a declared type."
  @spec ash_type(atom()) :: module()
  def ash_type(type), do: Map.fetch!(@types, type)

  @doc "Whether an attribute name belongs to the operator."
  @spec name?(atom()) :: boolean()
  def name?(name), do: name |> Atom.to_string() |> String.starts_with?(@prefix)

  @doc """
  The fields the resource being compiled was given (called by `use Samen.Resource`). A wrong declaration is a `CompileError`
  at the resource's `use` line.
  """
  @spec compile!(Macro.Env.t()) :: [field()]
  def compile!(%Macro.Env{} = env) do
    case declared(Application.compile_env(env, :samen_core, :operator_fields, %{}), inspect(env.module)) do
      {:ok, fields} -> fields
      {:error, message} -> raise CompileError, file: env.file, line: env.line, description: message
    end
  end

  @doc "The fields `config` declares for the resource named `key`, or what is wrong with the declaration."
  @spec declared(term(), String.t()) :: {:ok, [field()]} | {:error, String.t()}
  def declared(config, key) when is_map(config) do
    case Enum.find(Map.keys(config), &(not is_binary(&1))) do
      nil -> config |> Map.get(key, []) |> fields(key)
      other -> {:error, "config :samen_core, :operator_fields: a key is the name of the resource as text, got: #{inspect(other)}"}
    end
  end

  def declared(config, _key),
    do: {:error, "config :samen_core, :operator_fields takes a map of resource names and their fields, got: #{inspect(config)}"}

  defp fields(declarations, key) do
    names = if Keyword.keyword?(declarations), do: Keyword.keys(declarations), else: []

    cond do
      not Keyword.keyword?(declarations) ->
        {:error, "#{key}: `:operator_fields` takes a keyword list of fields, got: #{inspect(declarations)}"}

      names != Enum.uniq(names) ->
        {:error, "#{key}: operator field `#{hd(names -- Enum.uniq(names))}` is declared twice"}

      true ->
        Enum.reduce_while(declarations, {:ok, []}, fn {name, options}, {:ok, fields} ->
          case problem(name, options) do
            nil -> {:cont, {:ok, fields ++ [field(name, options)]}}
            problem -> {:halt, {:error, "#{key}: operator field `#{name}` #{problem}"}}
          end
        end)
    end
  end

  defp field(name, options) do
    %{
      name: String.to_atom(@prefix <> Atom.to_string(name)),
      declared: name,
      type: options[:type],
      label: options[:label] || name |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize(),
      vault: options[:vault],
      not_personal: options[:not_personal],
      values: options[:values],
      written_by: Keyword.get(options, :written_by, :operator),
      required: Keyword.get(options, :required, false),
      api: Keyword.get(options, :api, false)
    }
  end

  # what is wrong with one declaration, or nil
  defp problem(name, options) do
    cond do
      name?(name) or not Regex.match?(~r/\A[a-z][a-z0-9_]{0,39}\z/, Atom.to_string(name)) ->
        "is not a name for an operator field: at most 40 lowercase letters, digits and underscores, starting with a letter; the " <>
          "framework adds the `#{@prefix}` itself"

      not Keyword.keyword?(options) ->
        "takes a keyword list, got: #{inspect(options)}"

      unknown = Enum.find(Keyword.keys(options), &(&1 not in @options)) ->
        "has the unknown option `#{unknown}`; it takes #{Enum.map_join(@options, ", ", &"`#{&1}:`")}"

      not is_map_key(@types, options[:type]) ->
        "has the type #{inspect(options[:type])}; the types are #{Enum.map_join(types(), ", ", &inspect/1)}"

      not (is_nil(options[:label]) or text?(options[:label])) ->
        "`label:` is text, got: #{inspect(options[:label])}"

      true ->
        privacy_problem(options) || values_problem(options) || use_problem(options)
    end
  end

  defp use_problem(options) do
    flag = Enum.find([:required, :api], &(Keyword.has_key?(options, &1) and options[&1] not in [true, false]))
    writer = Keyword.get(options, :written_by, :operator)

    cond do
      flag -> "`#{flag}:` is true or false, got: #{inspect(options[flag])}"
      writer not in @writers -> "`written_by:` is `:operator` or `:tenant`, got: #{inspect(writer)}"
      options[:required] == true and writer == :operator -> "is `required:`, but the people who fill in the forms may not write it: say `written_by: :tenant` too"
      true -> nil
    end
  end

  defp privacy_problem(options) do
    type = options[:type]

    case {Keyword.fetch(options, :vault), Keyword.fetch(options, :not_personal)} do
      {{:ok, _}, :error} when type == :choice ->
        "is a closed list, and a closed list is not kept in a vault: say `not_personal: \"<reason>\"`, or make it `:text`"

      {{:ok, vault}, :error} ->
        if vault in [nil, true, false] or not is_atom(vault), do: "`vault:` takes the name of a vault, such as `:pii_tax_id`, got: #{inspect(vault)}"

      {:error, {:ok, _}} when type in @always_vaulted ->
        "of type `#{type}` is kept in a vault: say `vault: :pii_…`"

      {:error, {:ok, reason}} ->
        unless text?(reason), do: "`not_personal:` takes the reason as text, got: #{inspect(reason)}"

      _ ->
        "says either `vault: :pii_…` (the value is about a person: it is masked, exported and erased) or `not_personal: \"<reason>\"` " <>
          "(it is stored in clear), and not both"
    end
  end

  defp values_problem(options) do
    values = options[:values]

    cond do
      options[:type] != :choice and values != nil -> "has `values:`, which only a `:choice` has"
      options[:type] != :choice -> nil
      is_list(values) and values != [] and Enum.all?(values, &is_atom/1) and values == Enum.uniq(values) -> nil
      true -> "is a closed list: `values:` takes its values, each once, such as `[:gold, :silver]`"
    end
  end

  defp text?(value), do: is_binary(value) and String.trim(value) != ""

  @doc """
  Whether a resource with these attributes holds sign-in data: a password, the digest of a token, or the counter of failed
  attempts. It takes no operator field.
  """
  @spec sign_in?([atom()]) :: boolean()
  def sign_in?(names), do: :password_hash in names or :token_digest in names or [:key_value, :failure_count] -- names == []

  @doc "The names of the fields of `resource` that only the operator writes."
  @spec operator_written(module() | map()) :: [atom()]
  def operator_written(resource), do: for(%{written_by: :operator, name: name} <- Samen.Info.operator_fields(resource), do: name)

  @doc "The names of the required fields of `resource`."
  @spec required(module() | map()) :: [atom()]
  def required(resource), do: for(%{required: true, name: name} <- Samen.Info.operator_fields(resource), do: name)

  @doc "What the catalogue, the API's help and MCP say of `field` next to its label."
  @spec description(field()) :: String.t()
  def description(%{label: label}), do: "#{label}, a field of the operator's own"

  @doc "The context of a write a person makes in a form or an import: a required field has to be filled in (`Samen.OperatorFields.Required`)."
  @spec person_context() :: map()
  def person_context, do: %{samen_person_write: true}

  @doc "What `changeset` sets `name` to: `{:ok, value}`, or `:error` when it leaves the field alone."
  @spec written(Ash.Changeset.t(), atom()) :: {:ok, term()} | :error
  def written(changeset, name) do
    with :error <- Map.fetch(changeset.attributes, name), do: Keyword.fetch(changeset.atomics, name)
  end

  # ---------------------------------------------------------------------------
  # The columns

  @doc "The stored column of each operator field of `resource`."
  @spec columns(module()) :: [column()]
  def columns(resource) do
    catalog = Map.new(Samen.Catalog.fields(resource), &{&1.logical_name, &1})

    for field <- Samen.Info.operator_fields(resource) do
      attribute = Ash.Resource.Info.attribute(resource, field.name)
      %{table_name: table, column_name: column, type: type} = Map.fetch!(catalog, Atom.to_string(field.name))
      %{field: field, table: table, column: column, storage: storage(attribute), catalog_type: type}
    end
  end

  defp storage(attribute) do
    case Ash.Type.storage_type(attribute.type, attribute.constraints) do
      :string -> :text
      storage -> storage
    end
  end

  @doc """
  The clearances the clear text and date fields of `resource` need before `mix samen.verify.pii_classify` passes: the
  attributes for `Samen.NonPii.register/1`, with the declared reason, without the two people who sign.
  """
  @spec clearances(module()) :: [map()]
  def clearances(resource) do
    [key] = Ash.Resource.Info.primary_key(resource)
    subject = Ash.Resource.Info.attribute(resource, key).source

    for %{field: %{vault: nil, type: type} = field} = column <- columns(resource), type in [:string, :text, :date] do
      %{table_name: column.table, column_name: column.column, subject_column: Atom.to_string(subject), reason: field.not_personal}
    end
  end

  # ---------------------------------------------------------------------------
  # Config, build and database agree

  @doc "The upgrade-guide step for operator fields."
  @spec guide() :: String.t()
  def guide, do: @guide

  @doc "The fields declared in the running app's config."
  @spec config() :: term()
  def config, do: Application.get_env(:samen_core, :operator_fields, %{})

  @doc "`:ok`, or the refusal `Samen.Schema.Status.check/2` answers when a declared field is not in the build or the database."
  @spec check(module(), String.t()) :: :ok | {:error, {:operator_fields, %{component: String.t(), problems: [String.t()]}}}
  def check(repo, component) do
    case problems(repo) do
      [] -> :ok
      problems -> {:error, {:operator_fields, %{component: component, problems: problems}}}
    end
  end

  @doc "What does not agree, one sentence each. Only the resources of `repo` are looked for in its database."
  @spec problems(module()) :: [String.t()]
  def problems(repo) do
    case resources(config()) do
      {:ok, resources} -> resources |> Enum.filter(&(AshPostgres.DataLayer.Info.repo(&1, :mutate) == repo)) |> Enum.flat_map(&missing(repo, &1))
      {:error, problems} -> problems
    end
  end

  @doc "The resources `config` names, or what is wrong: a name that is no resource, a wrong declaration, a build with other fields."
  @spec resources(term()) :: {:ok, [module()]} | {:error, [String.t()]}
  def resources(config) when is_map(config) do
    named = for key <- config |> Map.keys() |> Enum.sort(), do: resource(config, key)

    case for {:error, problem} <- named, do: problem do
      [] -> {:ok, for({:ok, resource} <- named, do: resource)}
      problems -> {:error, problems}
    end
  end

  def resources(config) do
    {:error, message} = declared(config, "")
    {:error, [message]}
  end

  defp resource(config, key) do
    with {:ok, fields} <- declared(config, key) do
      module = Module.concat([key])
      current = Samen.Suite.Names.current(module)

      cond do
        current != module ->
          {:error, "`:operator_fields` names #{key}, which is #{inspect(current)} now: declare the fields under that name."}

        not (Code.ensure_loaded?(module) and Spark.Dsl.is?(module, Ash.Resource) and Samen.Info.abbrev(module) != nil) ->
          {:error, "`:operator_fields` names #{key}, which is no resource of this app."}

        Samen.Info.operator_fields(module) != fields ->
          {:error,
           "#{key} was built with other operator fields than the config declares. Declare them in config/config.exs, not in " <>
             "config/runtime.exs, and build again."}

        true ->
          {:ok, module}
      end
    end
  end

  defp missing(repo, resource) do
    columns = columns(resource)

    %{rows: rows} =
      repo.query!("SELECT column_name FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = $1", [
        Samen.Catalog.table_name(resource)
      ])

    present = List.flatten(rows)

    for %{column: column, table: table, field: field} <- columns, column not in present do
      "The operator field `#{field.declared}` of #{inspect(resource)} has no column #{table}.#{column} in this database: run " <>
        "`mix samen.gen.operator_fields`, then `mix ecto.migrate`, before the app starts with it."
    end
  end
end
