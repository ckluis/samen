defmodule Samen.Web.Records do
  @moduledoc """
  The record surface's shared rules (ADR-056 D1/D2): which governed resource a mount serves, which columns and form fields
  it has, the one bounded read, and the one governed create that the LiveView (`Samen.Web.Records.IndexLive`) and the
  plain-POST fallback (`Samen.Web.Records.RecordsController`) both run.

  ## The resource is named by the mount, never by a request

  `samen_records_routes/3` carries the resource module on the mount (`:records_resource`); a request names nothing.
  `resource/1` serves it only when ALL five hold: it is a resource of the mount's domain; it has an `org_id` attribute;
  `Samen.Indexing.classify/1` says `:org_scoped`; it is not framework-internal (`Samen.Info.internal?/1`); and it declares
  `keyset_sort: :inserted_at`. Any other resource: the mount serves nothing.

  ## The screen holds the organisation boundary itself

  Every query of the screen (`page/3`, the archive and restore lookup) carries `org_id == <the acting organisation>`, taken
  from the gate-resolved scope, whatever the resource's policy lets through; `create/4` sets `org_id` from the same scope.

  ## Columns and fields

    * COLUMNS - every public attribute and every PII attribute of the resource, minus the identity, tenancy and bookkeeping
      columns (`Samen.Web.Csv.forbidden_columns/0` and `archived_at`), in declaration order, then the operator's own fields
      (`Samen.OperatorFields`).
    * FORM FIELDS - the columns the resource's `:create` action accepts whose type a text, number or checkbox input carries.
      An operator's field is on the form when it is declared `written_by: :tenant`, with the input of its type.
      `org_id` is never a field: the organisation comes from the server-side gate (`create/4`).

  ## One read

  `page/3` is `Samen.Web.Reads.page!/3` (keyset, bounded, narrowed to the acting organisation) followed by
  `Samen.Api.PiiResolution` on the acting scope's plane: clear for the tenant over its own organisation, `%Samen.Masked{}`
  (`••••`) on the operator plane.

  ## One create

  `create/4` runs the resource's own `:create` action with the acting scope. The posted values are cut down to the form
  fields (an `org_id`, `id` or any other posted key is dropped), and the organisation is set from the gate.
  """

  require Ash.Query

  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.Reads
  alias Samen.Web.Reads.Guard

  @hidden_columns [:archived_at]

  @typedoc "A column of the record table. `operator` is the declaration of an operator's field (`Samen.OperatorFields`), else nil."
  @type column :: %{name: atom(), label: String.t(), pii?: boolean(), operator: Samen.OperatorFields.field() | nil}

  @typedoc "A field of the create form."
  @type field :: %{name: atom(), label: String.t(), pii?: boolean(), kind: :text | :number | :checkbox}

  @doc """
  The governed resource this mount serves: `{:ok, module}`, or `{:error, :unknown_resource}` (the mount serves nothing).

  A resource is served only when ALL of these hold: it is a resource of the mount's domain; it has an `org_id` attribute;
  `Samen.Indexing.classify/1` calls it `:org_scoped` (an authorizer whose policy names `Samen.Policy.OrgScope`); it is not
  framework-internal (`Samen.Info.internal?/1`); and it declares `keyset_sort: :inserted_at`, the sort the page walks (so the
  tenant keyset index `(org_id, inserted_at, id)` serves it).
  """
  @spec resource(Mount.t() | nil) :: {:ok, module()} | {:error, :unknown_resource}
  def resource(%Mount{} = mount) do
    module = Mount.label(mount, :records_resource, nil)
    module = if is_atom(module) and not is_nil(module), do: Samen.Suite.Names.current(module)

    if module != nil and servable?(module, mount),
      do: {:ok, module},
      else: {:error, :unknown_resource}
  end

  def resource(_), do: {:error, :unknown_resource}

  defp servable?(module, mount) do
    Code.ensure_loaded?(module) and Mount.serves?(mount, module) and
      Ash.Resource.Info.attribute(module, :org_id) != nil and
      Samen.Indexing.classify(module) == :org_scoped and
      not Samen.Info.internal?(module) and
      Samen.Info.keyset_sort(module) == :inserted_at
  end

  @doc """
  The records mount an operator mount names (`records:` of `Samen.Web.Router.samen_operator_routes/2`); a request names nothing.
  """
  @spec operator_mount(Mount.t()) :: Mount.t()
  def operator_mount(%Mount{} = mount) do
    domain = Mount.label(mount, :records_domain, mount.domain)
    Mount.new(:records, domain, mount.repo, labels: %{records_resource: Mount.label(mount, :records_resource, nil)})
  end

  @doc """
  The columns of `resource`, in declaration order, the operator's own fields (`Samen.OperatorFields`) last and under their
  declared label. An operator's field needs no `api: true` to be a column here.
  """
  @spec columns(module()) :: [column()]
  def columns(resource) do
    pii = pii_names(resource)
    fields = OperatorFields.fields(resource)

    own =
      resource
      |> Ash.Resource.Info.attributes()
      |> Enum.filter(&(&1.public? and not Samen.OperatorFields.name?(&1.name)))
      |> Enum.reject(&(&1.name in Samen.Web.Csv.forbidden_columns() or &1.name in @hidden_columns))
      |> Enum.map(&%{name: &1.name, label: label(&1.name), pii?: &1.name in pii, operator: nil})

    own ++ Enum.map(fields, &%{name: &1.name, label: &1.label, pii?: &1.vault != nil, operator: &1})
  end

  @doc """
  The create form's fields for `resource`: the accepted columns an input can carry. The operator's fields have inputs of their own
  (`Samen.Web.OperatorFields.inputs/1`).
  """
  @spec form_fields(module()) :: [field()]
  def form_fields(resource) do
    accepted =
      case Ash.Resource.Info.action(resource, :create) do
        %{accept: accept} when is_list(accept) -> accept
        _ -> []
      end

    pii = Map.new(Samen.Pii.Info.pii_attributes(resource), &{&1.name, &1.type})

    for %{name: name, pii?: pii?, operator: nil} = col <- columns(resource),
        name in accepted,
        type = Map.get(pii, name) || attribute_type(resource, name),
        kind = input_kind(type),
        kind != nil do
      %{name: name, label: col.label, pii?: pii?, kind: kind}
    end
  end

  @doc "Whether `resource` can be archived (the substrate behind the archive and restore controls)."
  @spec archivable?(module()) :: boolean()
  def archivable?(resource), do: Samen.Archival.archivable?(resource)

  @doc """
  One bounded keyset page of the mount's records for `scope`, newest first when the state says so, PII resolved on the acting
  scope's plane. A failed read is an empty page with `error: :unavailable`, never an unbounded or a plaintext fallback.
  """
  @spec page(Mount.t(), Samen.Scope.t(), Samen.Web.ListState.t()) :: Samen.Web.Page.t()
  def page(%Mount{} = mount, scope, %Samen.Web.ListState{} = state) do
    Guard.page(:records_page, scope, state, fn ->
      {:ok, resource} = resource(mount)

      base =
        if state.show_archived and archivable?(resource),
          do: Ash.Query.for_read(resource, :archived),
          else: Ash.Query.new(resource)

      page =
        base
        |> in_org(scope)
        |> Ash.Query.ensure_selected(Enum.map(columns(resource), & &1.name))
        |> Reads.page!(state, scope: scope, filter_fields: filter_fields(resource))

      %{page | items: Samen.Api.PiiResolution.resolve(page.items, resource, actor_of(scope), repo: mount.repo)}
    end)
  end

  @doc """
  The record `id` of the acting organisation, archived or not: `{:ok, record}` (its id only, no field is read),
  `{:error, :not_found}` (the same for another organisation's record, an unknown id and a malformed one) or
  `{:error, :unavailable}`.
  """
  @spec find(Mount.t(), Samen.Scope.t(), term()) :: {:ok, term()} | {:error, :not_found | :unavailable | :unknown_resource}
  def find(%Mount{} = mount, scope, id) do
    with {:ok, resource} <- resource(mount),
         {:ok, %{record: record}} <- locate(:records_find, resource, scope, id, [:id]),
         do: {:ok, record}
  end

  @doc """
  The record `id` of the acting organisation as the screen shows it: `{:ok, %{record: record, archived?: boolean}}`, every column
  read and resolved on the acting scope's plane like `page/3`. The refusals are those of `find/3`.
  """
  @spec one(Mount.t(), Samen.Scope.t(), term()) ::
          {:ok, %{record: term(), archived?: boolean()}} | {:error, :not_found | :unavailable | :unknown_resource}
  def one(%Mount{} = mount, scope, id) do
    with {:ok, resource} <- resource(mount),
         {:ok, found} <- locate(:records_one, resource, scope, id, [:id | Enum.map(columns(resource), & &1.name)]) do
      [record] = Samen.Api.PiiResolution.resolve([found.record], resource, actor_of(scope), repo: mount.repo)
      {:ok, %{found | record: record}}
    end
  end

  @doc """
  Those of `ids` that are records of the acting organisation, archived or not, as given. Ids only: no field is read. A mount that
  serves nothing and a failed read answer `[]`.
  """
  @spec present(Mount.t(), Samen.Scope.t(), [term()]) :: [String.t()]
  def present(%Mount{} = mount, scope, ids) do
    uuids = for id <- Enum.uniq(ids), {:ok, uuid} <- [Guard.cast_id(id)], into: %{}, do: {uuid, id}
    wanted = Map.keys(uuids)

    with [_ | _] <- wanted, {:ok, resource} <- resource(mount) do
      Guard.run(:records_present, scope, fn ->
        for {query, _archived?} <- live_and_archived(resource),
            record <- query |> in_org(scope) |> Ash.Query.filter(id in ^wanted) |> Ash.Query.select([:id]) |> Ash.Query.limit(length(wanted)) |> Ash.read!(scope: scope),
            do: Map.fetch!(uuids, record.id)
      end)
      |> Guard.value([])
    else
      _ -> []
    end
  end

  defp locate(name, resource, scope, id, fields) do
    with {:ok, uuid} <- Guard.cast_id(id) do
      found =
        Guard.run(name, scope, fn ->
          Enum.find_value(live_and_archived(resource), fn {query, archived?} ->
            record = query |> in_org(scope) |> Ash.Query.filter(id == ^uuid) |> Ash.Query.select(fields) |> Ash.Query.limit(1) |> Ash.read_one!(scope: scope)
            record && %{record: record, archived?: archived?}
          end)
        end)

      case found do
        {:ok, nil} -> {:error, :not_found}
        {:ok, found} -> {:ok, found}
        {:error, :forbidden} -> {:error, :not_found}
        {:error, _} -> {:error, :unavailable}
      end
    end
  end

  # The live rows, then the archived ones where the resource has them: a record is one or the other.
  defp live_and_archived(resource) do
    archived = if archivable?(resource), do: [{Ash.Query.for_read(resource, :archived), true}], else: []
    [{Ash.Query.new(resource), false} | archived]
  end

  @doc """
  Create one record in `org_id` as `scope` through the resource's governed `:create` action.

  `params` is the posted map (`%{"name" => "x", ...}`); only the form fields are taken from it, and `org_id` is `org_id`, the
  one the server-side gate resolved. Returns `{:ok, record}`, `{:error, :forbidden}`, `{:error, :unavailable}` (nothing was
  saved) or `{:error, {:invalid, [message]}}` (value-free field messages).
  """
  @spec create(Mount.t(), String.t(), Samen.Scope.t(), map()) ::
          {:ok, term()} | {:error, :forbidden | :unavailable | :unknown_resource | {:invalid, [String.t()]}}
  def create(%Mount{} = mount, org_id, %Samen.Scope{} = scope, params) when is_binary(org_id) do
    with {:ok, resource} <- resource(mount), :ok <- map_params(params) do
      attrs = permitted(resource, params) |> Map.merge(OperatorFields.attrs(resource, params)) |> Map.put(:org_id, org_id)

      result =
        Guard.write(:records_create, org_id, fn ->
          resource |> Ash.Changeset.for_create(:create, attrs, scope: scope, context: Samen.OperatorFields.person_context()) |> Ash.create()
        end)

      case result do
        {:ok, record} -> {:ok, record}
        {:error, kind} when kind in [:forbidden, :unavailable] -> {:error, kind}
        {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
        {:error, %Ash.Error.Invalid{errors: errors}} -> {:error, {:invalid, messages(errors, resource)}}
        {:error, _other} -> {:error, :unavailable}
      end
    end
  end

  @doc "Archive (`:archive`) or restore (`:restore`) the record `id` for `scope`: `:ok` or `{:error, reason}`."
  @spec set_archived(Mount.t(), Samen.Scope.t(), :archive | :restore, String.t()) :: :ok | {:error, term()}
  def set_archived(%Mount{} = mount, scope, which, id) when which in [:archive, :restore] do
    with {:ok, resource} <- resource(mount),
         true <- archivable?(resource) || {:error, :not_archivable},
         {:ok, uuid} <- Guard.cast_id(id) do
      Guard.write(:records_archive, scope, fn -> do_set_archived(resource, scope, which, uuid) end)
    end
  end

  defp do_set_archived(resource, scope, which, uuid) do
    query = if which == :restore, do: Ash.Query.for_read(resource, :archived), else: Ash.Query.new(resource)

    case query |> in_org(scope) |> Ash.Query.filter(id == ^uuid) |> Ash.Query.limit(1) |> Ash.read_one(scope: scope) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, record} ->
        result =
          if which == :archive,
            do: Samen.Archival.archive(record, scope: scope),
            else: Samen.Archival.restore(record, scope: scope)

        with {:ok, _} <- result, do: :ok

      {:error, _} = error ->
        error
    end
  end

  @doc "What the cell of `column` shows of `record`: an operator's field in the form of its type, any other as `cell/1` writes it."
  @spec cell(column(), struct() | map()) :: String.t() | struct()
  def cell(%{operator: nil, name: name}, record), do: record |> Map.get(name) |> cell()
  def cell(%{operator: field, name: name}, record), do: OperatorFields.text(field, Map.get(record, name))

  @doc "The text a cell shows: the value for a clear one, `••••` for a masked one, nothing for an absent one."
  @spec cell(term()) :: String.t()
  def cell(nil), do: ""
  def cell(%Samen.Masked{}), do: Samen.Masked.mask()
  def cell(%Ash.ForbiddenField{}), do: Samen.Masked.mask()
  def cell(%DateTime{} = v), do: Calendar.strftime(v, "%Y-%m-%d %H:%M")
  def cell(%NaiveDateTime{} = v), do: Calendar.strftime(v, "%Y-%m-%d %H:%M")
  def cell(%Date{} = v), do: Date.to_iso8601(v)
  def cell(%Decimal{} = v), do: Decimal.to_string(v, :normal)
  def cell(v) when is_binary(v), do: v
  def cell(v) when is_boolean(v) or is_number(v) or is_atom(v), do: to_string(v)
  def cell(v) when is_list(v), do: Enum.map_join(v, ", ", &cell/1)
  def cell(_structured), do: "(structured value)"

  # -- internals ---------------------------------------------------------------------------------------------------

  defp map_params(params) when is_map(params), do: :ok
  defp map_params(_params), do: {:error, {:invalid, ["The form is not valid"]}}

  # The page's own organisation boundary: every query of the screen is narrowed to the organisation the gate resolved
  # (the acting scope's), whatever the resource's policy lets through. No organisation, no rows (the read raises and the
  # page is the honest "unavailable").
  defp in_org(query, scope) do
    case actor_of(scope) do
      %{org_id: org_id} when is_binary(org_id) -> Ash.Query.filter(query, org_id == ^org_id)
      _ -> raise ArgumentError, "the record screen reads only for an acting organisation"
    end
  end

  defp permitted(resource, params) do
    for %{name: name, kind: kind} <- form_fields(resource),
        Map.has_key?(params, Atom.to_string(name)),
        into: %{} do
      value = Map.fetch!(params, Atom.to_string(name))
      {name, if(kind == :checkbox, do: value in ["true", "on"], else: value)}
    end
  end

  # The plain, non-PII text columns the filter box searches (a vaulted column holds a token, never searchable).
  defp filter_fields(resource) do
    pii = pii_names(resource)

    for %{name: name} <- columns(resource), name not in pii, string_attribute?(resource, name), do: name
  end

  defp string_attribute?(resource, name) do
    match?(Ash.Type.String, attribute_type(resource, name)) or match?(Ash.Type.CiString, attribute_type(resource, name))
  end

  defp attribute_type(resource, name) do
    case Ash.Resource.Info.attribute(resource, name) do
      %{type: type} -> Ash.Type.get_type(type)
      _ -> nil
    end
  end

  defp input_kind(type) do
    case Ash.Type.get_type(type) do
      t when t in [Ash.Type.String, Ash.Type.CiString] -> :text
      t when t in [Ash.Type.Integer, Ash.Type.Float, Ash.Type.Decimal] -> :number
      Ash.Type.Boolean -> :checkbox
      _ -> nil
    end
  end

  defp pii_names(resource), do: Enum.map(Samen.Pii.Info.pii_attributes(resource), & &1.name)

  defp label(name), do: name |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  # Field messages without the values: a required field and an invalid one, named by the field's label.
  defp messages(errors, resource) do
    errors
    |> Enum.flat_map(fn
      %{field: field} = error when not is_nil(field) ->
        what = if match?(%Ash.Error.Changes.Required{}, error), do: "is required", else: "is not valid"
        column = Enum.find(columns(resource), &(&1.name == field))
        [if(column, do: "#{column.label} #{what}", else: "A value #{what}")]

      _ ->
        ["The form is not valid"]
    end)
    |> Enum.uniq()
  end

  defp actor_of(%Samen.Scope{actor: actor}), do: actor
  defp actor_of(actor) when is_map(actor), do: actor
  defp actor_of(_), do: %{}
end
