defmodule Samen.Migration do
  @moduledoc """
  `Samen.Migration` — the catalog-in-migration-transaction mechanism (T1.2 / S0.4).

  ## Why a wrapper macro and not a codegen extension

  Ash's `mix ash.codegen` emits DDL operations (table/column create/drop) into an
  Ecto migration. It has no hook to emit *data* rows (the doc's
  `INSERT INTO fld_field`) alongside that DDL, and the AshPostgres migration
  generator's operation set is closed — extending it to interleave catalog INSERTs
  would mean forking `ash_postgres`'s migration generator (fragile, high-surface).

  A migration *wrapper macro* is far more tractable and gives the exact guarantee
  the doc asks for. Ecto already runs each migration's `up/0`/`down/0` inside ONE
  Postgres transaction (unless `@disable_ddl_transaction true`). So if the DDL and
  the catalog `INSERT`s are emitted from the *same* `up/0`, they are literally the
  doc's `BEGIN; ALTER TABLE ...; INSERT INTO fld_field ...; COMMIT` — atomic and
  fail-closed by construction. A crash between the DDL and the catalog write rolls
  back BOTH; nothing extra is required.

  ## Fail-closed under `@disable_ddl_transaction true` (Gate-0 fix #4)

  Migrations that disable the DDL transaction (`CREATE INDEX CONCURRENTLY`, chunked
  backfills — plan K2 carve-outs) MUST NOT call `catalog_sync/1,2`. If they do,
  the catalog INSERT would run *outside* a transaction, and a crash after the DDL
  but before the catalog write would produce a real column with no catalog row —
  violating the fail-closed guarantee.

  `catalog_sync/1,2` detects `@disable_ddl_transaction true` at runtime (when the
  migration's `change/0` or `up/0` executes) via the caller module's `__migration__/0`
  callback injected by Ecto. It raises `RuntimeError` with a clear diagnostic naming
  the fix. There is no workaround: fix the migration to run inside a transaction, or
  use the C1 `catalog_parity` verifier to detect the drift post-migration (the plan's
  approved fallback for the carve-out cases).

  ### Why runtime, not compile-time

  `use Ecto.Migration` (called inside `Samen.Migration.__using__/1`) injects
  `@disable_ddl_transaction false` via its own `__using__/1` macro. If the user then
  writes `@disable_ddl_transaction true` AFTER `use Samen.Migration`, Elixir's module
  attribute semantics mean the last write wins — at `@before_compile` time Ecto
  captures the final value into `__migration__/0`. Because `catalog_sync` macros
  expand at function-clause compile time (interleaved with attribute writes), reading
  the attribute at macro-expansion time is NOT reliable. Reading `__migration__/0` at
  migration-run time (when `change/0`/`up/0` is actually called by `Ecto.Migrator`)
  is reliable and is the same value Ecto uses to decide whether to wrap a transaction.

  ## Parameterized inserts (spike note F4)

  SQL values come from developer-controlled compile-time identifiers (module names,
  attribute names, table names). We single-quote-escape them to defend against
  unexpected characters — proper parameterized inserts are not possible in DDL
  context migrations since Ecto's `execute/1,2` doesn't support `$1` style
  parameters in arbitrary SQL. The identifiers are never user input.

  ## Codegen scoping (spike note F2)

  `catalog_sync/1,2` accepts an `only:` option listing the *logical* attribute names
  that this migration added. When `only:` is given, the emitted reversible
  `execute` statements cover only those columns — the `down` step removes exactly
  those catalog rows without touching the rest of the table entry. Use `only:` for
  additive single-column migrations; omit it for bootstrap / full-table migrations.

  ## Usage

      defmodule MyApp.Repo.Migrations.CreateCatalog do
        use Samen.Migration

        def up do
          create_catalog_tables()
          # ... create resource tables ...
          catalog_sync([MyApp.Crm.Contact])
        end

        def down do
          catalog_sync_down([MyApp.Crm.Contact])
          drop(table(:my_table))
          drop(table(:fld_field))
          drop(table(:tam_table))
        end
      end

      defmodule MyApp.Repo.Migrations.AddPhone do
        use Samen.Migration

        def change do
          alter table(:com_contact) do
            add :com_phone, :text
          end

          # Scoped to the columns THIS migration changes — the `down` removes
          # exactly this column's catalog row.
          catalog_sync([MyApp.Crm.Contact], only: [:phone])
        end
      end

  """

  defmacro __using__(opts) do
    {phase, ecto_opts} = Keyword.pop(opts, :phase)

    if phase not in [nil, :expand, :contract] do
      raise ArgumentError,
            "use Samen.Migration, phase: must be :expand or :contract, got #{inspect(phase)}"
    end

    quote do
      use Ecto.Migration, unquote(ecto_opts)

      # A migration declares itself expand or contract. The down/0 CI check
      # (`Samen.Migration.DownCheck`) exercises every :expand migration's down/0
      # in a scratch DB; :contract migrations are covered by PITR (doc §runs 2b),
      # not down/0.
      @doc false
      def __samen_phase__, do: unquote(phase)

      import Samen.Migration,
        only: [
          catalog_sync: 1,
          catalog_sync: 2,
          catalog_sync_down: 1,
          catalog_sync_down: 2,
          create_catalog_tables: 0,
          create_tnt_field_table: 0,
          create_tnt_object_table: 0,
          create_tnt_record_table: 0,
          create_migration_meta_table: 0,
          expand_setup: 0,
          expand_setup: 1,
          contract_setup: 1,
          contract_setup: 2,
          add_nullable_column: 3,
          add_nullable_column: 4,
          concurrent_index: 2,
          concurrent_index: 3,
          concurrent_unique_index: 3,
          create_org_keyset_indexes: 1,
          create_org_keyset_indexes: 2,
          drop_org_keyset_indexes: 1,
          drop_org_keyset_indexes: 2,
          create_jsonb_path_index: 3,
          create_jsonb_path_index: 4,
          drop_jsonb_path_index: 3,
          drop_jsonb_path_index: 4,
          chunked_backfill: 3,
          chunked_backfill: 4,
          set_not_null: 3,
          set_not_null: 4,
          drop_not_null: 3
        ]
    end
  end

  # ---------------------------------------------------------------------------
  # Expand/contract macros (T2.4). These inject `caller:` so the underlying
  # `Samen.Migration.ExpandContract` functions can read `__migration__/0` on the
  # migration module (the same technique catalog_sync uses for the DDL-tx guard)
  # and label meta rows with the migration name.
  # ---------------------------------------------------------------------------

  @doc "Expand-phase DDL timeout posture (lock 5s / statement 15s). See `Samen.Migration.ExpandContract.expand_setup/1`."
  defmacro expand_setup do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.expand_setup(caller: unquote(caller))
    end
  end

  @doc "See `expand_setup/0`. Pass `change_key:` to write the bake-window meta row."
  defmacro expand_setup(opts) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.expand_setup(
        Keyword.put(unquote(opts), :caller, unquote(caller))
      )
    end
  end

  @doc "Contract-phase gate + timeout posture. See `Samen.Migration.ExpandContract.contract_setup/2`."
  defmacro contract_setup(change_key) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.contract_setup(unquote(change_key), caller: unquote(caller))
    end
  end

  @doc "See `contract_setup/1`. Pass `bake_window: {n, unit}` to override the window (tests)."
  defmacro contract_setup(change_key, opts) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.contract_setup(
        unquote(change_key),
        Keyword.put(unquote(opts), :caller, unquote(caller))
      )
    end
  end

  @doc "Additive nullable column add. See `Samen.Migration.ExpandContract.add_nullable_column/4`."
  defmacro add_nullable_column(table, column, type) do
    quote do
      Samen.Migration.ExpandContract.add_nullable_column(
        unquote(table),
        unquote(column),
        unquote(type),
        []
      )
    end
  end

  @doc "See `add_nullable_column/3`."
  defmacro add_nullable_column(table, column, type, opts) do
    quote do
      Samen.Migration.ExpandContract.add_nullable_column(
        unquote(table),
        unquote(column),
        unquote(type),
        unquote(opts)
      )
    end
  end

  @doc "CREATE INDEX CONCURRENTLY carve-out (requires @disable_ddl_transaction true). See `Samen.Migration.ExpandContract.concurrent_index/3`."
  defmacro concurrent_index(table, columns) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.concurrent_index(
        unquote(table),
        unquote(columns),
        caller: unquote(caller)
      )
    end
  end

  @doc "See `concurrent_index/2`."
  defmacro concurrent_index(table, columns, opts) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.concurrent_index(
        unquote(table),
        unquote(columns),
        Keyword.put(unquote(opts), :caller, unquote(caller))
      )
    end
  end

  @doc """
  CREATE UNIQUE INDEX CONCURRENTLY on `table(column)`, LOUD about existing duplicates (requires
  `@disable_ddl_transaction true`). `opts` needs a literal `:name`. See
  `Samen.Migration.ExpandContract.concurrent_unique_index/3`.
  """
  defmacro concurrent_unique_index(table, column, opts) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.concurrent_unique_index(
        unquote(table),
        unquote(column),
        Keyword.put(unquote(opts), :caller, unquote(caller))
      )
    end
  end

  @doc "Chunked backfill carve-out (requires @disable_ddl_transaction true). See `Samen.Migration.ExpandContract.chunked_backfill/4`."
  defmacro chunked_backfill(repo, table, set_clause) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.chunked_backfill(
        unquote(repo),
        unquote(table),
        unquote(set_clause),
        caller: unquote(caller)
      )
    end
  end

  @doc "See `chunked_backfill/3`."
  defmacro chunked_backfill(repo, table, set_clause, opts) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.chunked_backfill(
        unquote(repo),
        unquote(table),
        unquote(set_clause),
        Keyword.put(unquote(opts), :caller, unquote(caller))
      )
    end
  end

  @doc "NOT NULL without a long ACCESS EXCLUSIVE scan (requires @disable_ddl_transaction true). See `Samen.Migration.ExpandContract.set_not_null/4`."
  defmacro set_not_null(repo, table, column) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.set_not_null(unquote(repo), unquote(table), unquote(column), caller: unquote(caller))
    end
  end

  @doc "See `set_not_null/3`; `opts` takes `:backfill` and `:chunk_size`."
  defmacro set_not_null(repo, table, column, opts) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.set_not_null(
        unquote(repo),
        unquote(table),
        unquote(column),
        Keyword.put(unquote(opts), :caller, unquote(caller))
      )
    end
  end

  @doc "The reverse of `set_not_null/3` (requires @disable_ddl_transaction true). See `Samen.Migration.ExpandContract.drop_not_null/4`."
  defmacro drop_not_null(repo, table, column) do
    caller = __CALLER__.module

    quote do
      Samen.Migration.ExpandContract.drop_not_null(unquote(repo), unquote(table), unquote(column), caller: unquote(caller))
    end
  end

  @doc "Create the samen_migration_meta bake-window table. See `Samen.Migration.ExpandContract.create_migration_meta_table/0`."
  defmacro create_migration_meta_table do
    quote do
      Samen.Migration.ExpandContract.create_migration_meta_table()
    end
  end

  @doc """
  Create the catalog storage tables. Call this from the bootstrap migration
  (before any resource tables exist).

  These tables are plain Ecto DDL — not Ash resources — to avoid the bootstrap
  chicken-and-egg (spike note F5).
  """
  defmacro create_catalog_tables do
    quote do
      create table(:tam_table, primary_key: false) do
        add(:tam_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
        add(:tam_table_name, :text, null: false)
        add(:tam_resource, :text, null: false)
      end

      create(unique_index(:tam_table, [:tam_table_name], name: "tam_table_name_index"))

      create table(:fld_field, primary_key: false) do
        add(:fld_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
        add(:fld_table_name, :text, null: false)
        add(:fld_column_name, :text, null: false)
        add(:fld_logical_name, :text, null: false)
        add(:fld_type, :text, null: false)
      end

      create(
        unique_index(:fld_field, [:fld_table_name, :fld_column_name],
          name: "fld_field_table_column_index"
        )
      )
    end
  end

  @doc """
  Create the `tnt_field` table — the Tier-1 tenant custom-field catalog
  (plan T3.8; vision doc §core "Every custom field is catalogued").

  A plain Ecto DDL table (like `tam_table`/`fld_field`), not an Ash resource:
  same bootstrap reasoning (you cannot catalog the catalog with the catalog
  mechanism), and it must exist before any `xxx_custom` bag write is validated.

  Unlike `fld_field` (system columns, org-agnostic), `tnt_field` is **org-scoped**
  (`tnt_org_id`) — one row per `(org, table, field)` custom-field definition.
  A UNIQUE index on that triple makes `Samen.CustomFields.define_field/1`'s upsert
  well-defined. There is deliberately **no FK** from any system table into a
  custom-field *value*: this table describes bag keys, the bag is a `:map` column,
  and the jsonb zone is sealed.
  """
  defmacro create_tnt_field_table do
    quote do
      create table(:tnt_field, primary_key: false) do
        add(:tnt_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
        add(:tnt_org_id, :uuid, null: false)
        add(:tnt_table_name, :text, null: false)
        add(:tnt_field_name, :text, null: false)
        add(:tnt_type, :text, null: false)
        add(:tnt_constraints, :map, null: false, default: fragment("'{}'::jsonb"))
        add(:tnt_pii_declared, :boolean, null: false, default: false)
        timestamps(type: :utc_datetime_usec)
      end

      create(
        unique_index(:tnt_field, [:tnt_org_id, :tnt_table_name, :tnt_field_name],
          name: "tnt_field_org_table_field_index"
        )
      )
    end
  end

  @doc """
  Bootstrap the `tnt_object` table — the **Tier-2 tenant custom-object catalog**
  (plan T3.9; vision doc §core "custom OBJECTS in `tnt_record` + `tnt_object`",
  malleability ladder rung 3, Twenty metadata model as SPEC).

  Like `tnt_field`, `tnt_object` is a plain Ecto DDL table (not an Ash resource) —
  same bootstrap reasoning: it must exist before any `tnt_record` write is
  validated against it, and you cannot catalog the tenant catalog with the catalog
  mechanism. Org-scoped: one row per `(org, object_key)` custom-object definition.

  A UNIQUE index on `(tnt_org_id, tnt_object_key)` makes the object-definition
  upsert well-defined. There is deliberately **no FK** from any *system* table into
  this table or into `tnt_record`: the tenant regime references OUT to system rows
  as validated opaque IDs, never the reverse (the one-way boundary, T3.9).
  """
  defmacro create_tnt_object_table do
    quote do
      create table(:tnt_object, primary_key: false) do
        add(:tnt_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
        add(:tnt_org_id, :uuid, null: false)
        # The logical object key (e.g. "vaccine_lot"). The `tnt_record` bag rows
        # for this object validate against `tnt_field` rows whose tnt_table_name is
        # the object's synthetic table name (see Samen.CustomObjects.object_table/1).
        add(:tnt_object_key, :text, null: false)
        add(:tnt_label, :text)
        # Whether this object definition is active (soft-disable without deleting
        # its records — a Tier-0-style config toggle).
        add(:tnt_enabled, :boolean, null: false, default: true)
        timestamps(type: :utc_datetime_usec)
      end

      create(
        unique_index(:tnt_object, [:tnt_org_id, :tnt_object_key],
          name: "tnt_object_org_key_index"
        )
      )
    end
  end

  @doc """
  Bootstrap the `tnt_record` table — **Tier-2 tenant custom-object rows** (plan
  T3.9; vision doc §core "custom OBJECTS in `tnt_record`").

  Unlike `tnt_field`/`tnt_object` (plain DDL catalog tables), `tnt_record` is the
  physical backing table for the `Samen.CustomObjects.Record` **Ash resource** — so
  its columns follow the abbrev-prefixed storage convention (`tnr_*`) that the base
  macro emits, and it inherits the universal columns (`tnr_id`, `tnr_org_id`,
  `tnr_inserted_at`, `tnr_updated_at`) plus org-scope policies. This migration
  creates the physical table; the resource is validated-at-write and org-scoped.

  ## The one-way boundary (T3.9)

  `tnr_object_key` scopes a record to its object definition; `tnr_attributes` is
  the validated jsonb bag (validated against the object's `tnt_field` rows, reusing
  the Tier-1 machinery). `tnr_refs` holds **opaque out-references** to system rows
  (validated opaque IDs), NOT foreign keys — so no referential edge is created FROM
  the system schema INTO `tnt_record`. There is deliberately **no FK** on this
  table pointing at a system table, and (enforced by the one-way-boundary verifier)
  no system resource may declare a relationship pointing back at `tnt_record`.
  """
  defmacro create_tnt_record_table do
    quote do
      # Column shapes match the base macro's injected core columns
      # (`Samen.Transformers.CoreAttributes`): `:utc_datetime` timestamps (second
      # precision), abbrev-prefixed `tnr_*`. No FK anywhere (one-way boundary).
      create table(:tnt_record, primary_key: false) do
        add(:tnr_object_key, :text, null: false)
        add(:tnr_attributes, :map, null: false, default: fragment("'{}'::jsonb"))
        # Opaque OUT-references to system rows: %{"role" => "<uuid>"} — validated as
        # opaque IDs, stored as data, NEVER a Postgres FK (one-way boundary).
        add(:tnr_refs, :map, null: false, default: fragment("'{}'::jsonb"))
        add(:tnr_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
        add(:tnr_org_id, :uuid, null: false)
        add(:tnr_inserted_at, :utc_datetime, null: false)
        add(:tnr_updated_at, :utc_datetime, null: false)
      end

      create(index(:tnt_record, [:tnr_org_id, :tnr_object_key], name: "tnt_record_org_object_index"))
    end
  end

  @doc """
  Create the tenant keyset index `(org_id, <keyset_sort>, id)` (ARCH-4, `Samen.Indexing`).
  Each entry of `indexes` is either

    * an Ash resource module — the index is DERIVED from the resource as it is now (a listed
      resource that is not org-scoped is skipped, one that cannot be inspected RAISES, never a
      silent skip). Use this in the migration that CREATES the table (the template and
      `gen.resource` migrations): the table is new, so the current shape is the right one; or
    * a literal `{table, columns, name}` — what `mix samen.gen.indexes` writes. The migration
      then states table, columns and index name itself, so it never changes meaning when a
      resource's `keyset_sort` (or any other code) changes later; a new shape gets a new name
      and a new migration.

  Inside the DDL transaction by default (the table was just created in this migration, so
  the build is instant). On a table that already holds rows pass `concurrently: true` in a
  migration that declares `@disable_ddl_transaction true` (the `concurrent_index/3` carve-out):
  the build then takes no write lock, and a same-named INVALID index (the leftover of a
  `CONCURRENTLY` build that failed or was cancelled) is dropped first — `IF NOT EXISTS` would
  otherwise skip it forever. Both forms are idempotent (`IF NOT EXISTS`).
  """
  defmacro create_org_keyset_indexes(resources, opts \\ []) do
    caller_module = __CALLER__.module

    quote do
      Samen.Migration.__org_keyset_indexes__(
        :up,
        unquote(caller_module),
        unquote(resources),
        unquote(opts)
      )
    end
  end

  @doc "The `down` counterpart of `create_org_keyset_indexes/2` (`DROP INDEX IF EXISTS`)."
  defmacro drop_org_keyset_indexes(resources, opts \\ []) do
    caller_module = __CALLER__.module

    quote do
      Samen.Migration.__org_keyset_indexes__(
        :down,
        unquote(caller_module),
        unquote(resources),
        unquote(opts)
      )
    end
  end

  @doc false
  def __org_keyset_indexes__(direction, caller_module, indexes, opts) do
    concurrently? = Keyword.get(opts, :concurrently, false)

    for entry <- List.wrap(indexes), spec <- org_keyset_spec!(entry) do
      quoted_cols = Enum.map_join(spec.columns, ", ", &quote_ident/1)

      case {direction, concurrently?} do
        {:up, true} ->
          Samen.Migration.ExpandContract.concurrent_index(spec.table, spec.columns,
            name: spec.name,
            caller: caller_module
          )

        {:up, false} ->
          Ecto.Migration.execute(
            "CREATE INDEX IF NOT EXISTS #{quote_ident(spec.name)} " <>
              "ON #{quote_ident(spec.table)} (#{quoted_cols})"
          )

        {:down, true} ->
          Ecto.Migration.execute("DROP INDEX CONCURRENTLY IF EXISTS #{quote_ident(spec.name)}")

        {:down, false} ->
          Ecto.Migration.execute("DROP INDEX IF EXISTS #{quote_ident(spec.name)}")
      end
    end

    :ok
  end

  defp org_keyset_spec!({table, columns, name})
       when is_binary(table) and is_list(columns) and is_binary(name) do
    [%{table: table, columns: columns, name: name}]
  end

  defp org_keyset_spec!(resource) do
    resource = Samen.Suite.Names.current(resource)

    case Samen.Indexing.classify(resource) do
      :not_org_scoped ->
        []

      {:error, reason} ->
        raise ArgumentError, "create_org_keyset_indexes: #{reason}"

      :org_scoped ->
        case Samen.Indexing.spec(resource) do
          {:ok, spec} -> [spec]
          {:error, reason} -> raise ArgumentError, "create_org_keyset_indexes: #{reason}"
        end
    end
  end

  defp quote_ident(name), do: "\"" <> String.replace(to_string(name), "\"", "\"\"") <> "\""

  @doc """
  An expression index serving an Ash `get_path(attr, path) == ^value` filter (e.g.
  `get_path(custom, ["crm_refs", "person_id"])`). AshPostgres renders that filter as
  `jsonb_extract_path_text(col::jsonb, $1::text, $2::text) = $3`; with the path and value bound
  the planner sees a constant path, so an index on the SAME expression serves it. No btree on the
  column can: it is a computed value. The index is PARTIAL (`WHERE <expr> IS NOT NULL`, which any
  `<expr> = $3` clause implies) so it holds only the rows that carry the key. The index name is
  `<table>_<attr>_<path>_idx`; pass `concurrently: true` (with `@disable_ddl_transaction true`) on a
  populated table.
  """
  defmacro create_jsonb_path_index(resource, attr, path, opts \\ []) do
    caller_module = __CALLER__.module

    quote do
      Samen.Migration.__jsonb_path_index__(
        :up,
        unquote(caller_module),
        unquote(resource),
        unquote(attr),
        unquote(path),
        unquote(opts)
      )
    end
  end

  @doc "The `down` counterpart of `create_jsonb_path_index/4`."
  defmacro drop_jsonb_path_index(resource, attr, path, opts \\ []) do
    caller_module = __CALLER__.module

    quote do
      Samen.Migration.__jsonb_path_index__(
        :down,
        unquote(caller_module),
        unquote(resource),
        unquote(attr),
        unquote(path),
        unquote(opts)
      )
    end
  end

  @doc false
  def __jsonb_path_index__(direction, caller_module, resource, attr, path, opts) do
    resource = Samen.Suite.Names.current(resource)
    table = AshPostgres.DataLayer.Info.table(resource)
    column = Ash.Resource.Info.attribute(resource, attr)

    if is_nil(column), do: raise(ArgumentError, "#{inspect(resource)} has no attribute #{inspect(attr)}")

    source = to_string(column.source || column.name)
    name = "#{table}_#{source}_#{Enum.join(path, "_")}_idx"
    keys = Enum.map_join(path, ", ", &("'" <> String.replace(&1, "'", "''") <> "'"))
    expr = "jsonb_extract_path_text(#{quote_ident(source)}, #{keys})"
    concurrently? = Keyword.get(opts, :concurrently, false)

    case {direction, concurrently?} do
      {:up, true} ->
        Samen.Migration.ExpandContract.__require_disabled_ddl_transaction__!(caller_module)
        Samen.Migration.ExpandContract.drop_invalid_index(table, name)

        Ecto.Migration.execute(
          "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{quote_ident(name)} " <>
            "ON #{quote_ident(table)} ((#{expr})) WHERE #{expr} IS NOT NULL"
        )

      {:up, false} ->
        Ecto.Migration.execute(
          "CREATE INDEX IF NOT EXISTS #{quote_ident(name)} " <>
            "ON #{quote_ident(table)} ((#{expr})) WHERE #{expr} IS NOT NULL"
        )

      {:down, true} ->
        Ecto.Migration.execute("DROP INDEX CONCURRENTLY IF EXISTS #{quote_ident(name)}")

      {:down, false} ->
        Ecto.Migration.execute("DROP INDEX IF EXISTS #{quote_ident(name)}")
    end

    :ok
  end

  @doc "See `catalog_sync/2`."
  defmacro catalog_sync(resources) do
    caller_module = __CALLER__.module

    quote do
      Samen.Migration.__catalog_sync__(unquote(caller_module), unquote(resources), [])
    end
  end

  @doc """
  Reconcile the catalog to the current `Ash.Resource.Info` for `resources`, inside
  the current migration transaction.

  Emitted as reversible `execute(up_sql, down_sql)` statements: running the
  migration forward INSERTs the catalog rows for the resources' current columns;
  running it in reverse DELETEs exactly those rows. Because these `execute`
  statements share the migration transaction with the DDL above them, the catalog
  write and the schema change commit or abort together.

  ## Options

    * `:only` — list of logical attribute names (atoms) to sync. When given, only
      those columns' `fld_field` rows are written; the `tam_table` entry's reverse
      is a no-op so rolling back a scoped column migration doesn't orphan the table
      row. Use this for additive single-column migrations (F2 codegen scoping).

  ## Fail-closed guarantee (Gate-0 fix #4)

  `catalog_sync` REFUSES to run (raises `RuntimeError`) when the calling migration
  module has `@disable_ddl_transaction true`. The check reads `caller.__migration__()`
  (set by Ecto's `@before_compile`) at runtime — not at compile time — because the
  `@disable_ddl_transaction` attribute can be set after `use Samen.Migration` and
  Ecto captures it at `@before_compile`, making the runtime value authoritative.
  """
  defmacro catalog_sync(resources, opts) do
    caller_module = __CALLER__.module

    quote do
      Samen.Migration.__catalog_sync__(unquote(caller_module), unquote(resources), unquote(opts))
    end
  end

  @doc """
  The `down` counterpart for bootstrap / full-sync migrations that did not use
  `change/0`. Removes all catalog rows for the given resources.
  """
  defmacro catalog_sync_down(resources) do
    quote do
      Samen.Migration.__catalog_sync_down__(unquote(resources), [])
    end
  end

  @doc "See `catalog_sync_down/1`."
  defmacro catalog_sync_down(resources, opts) do
    quote do
      Samen.Migration.__catalog_sync_down__(unquote(resources), unquote(opts))
    end
  end

  # ---------------------------------------------------------------------------
  # Gate-0 fix #4: runtime guard against @disable_ddl_transaction true.
  #
  # Called from __catalog_sync__/3 with the CALLER module name captured at
  # macro-expansion time. Reads caller.__migration__() which Ecto injected via
  # @before_compile — this is the authoritative value (the same one the Ecto
  # Migrator uses to decide whether to wrap a transaction).
  # ---------------------------------------------------------------------------
  @doc false
  def __guard_ddl_transaction__!(caller_module, what \\ :catalog_sync) do
    disabled =
      try do
        caller_module.__migration__()[:disable_ddl_transaction]
      rescue
        UndefinedFunctionError -> false
      end

    if disabled == true do
      raise RuntimeError, message: ddl_transaction_refusal(what, caller_module)
    end

    :ok
  end

  defp ddl_transaction_refusal(:catalog_sync, caller_module) do
    "catalog_sync/1,2 REFUSES to run under @disable_ddl_transaction true in " <>
      "#{inspect(caller_module)}. " <>
      "The catalog INSERT must share the DDL transaction — outside a transaction, " <>
      "a crash between the DDL and the catalog write leaves a real column with no " <>
      "catalog row (fail-open). Either (a) remove @disable_ddl_transaction from " <>
      "this migration, or (b) do not call catalog_sync here and instead rely on " <>
      "the C1 catalog_parity verifier to detect the drift post-migration."
  end

  defp ddl_transaction_refusal(:schema, caller_module) do
    "Samen.Schema.up/2 and down/2 REFUSES to run under @disable_ddl_transaction true in " <>
      "#{inspect(caller_module)}. " <>
      "The version stamp must commit in the same transaction as the DDL it records — outside one, " <>
      "a crash between the DDL and the stamp leaves tables the version table does not know about " <>
      "(or a version it has no tables for). Remove @disable_ddl_transaction from this migration."
  end

  # Runtime side, invoked from within a migration's change/up. `Ecto.Migration`'s
  # `execute/2` is imported by `use Ecto.Migration`, so we delegate directly.
  @doc false
  def __catalog_sync__(caller_module, resources, opts) do
    __guard_ddl_transaction__!(caller_module)

    resources
    |> List.wrap()
    |> Enum.each(&sync_resource_up(&1, opts))
  end

  @doc false
  def __catalog_sync_down__(resources, opts) do
    resources
    |> List.wrap()
    |> Enum.each(&sync_resource_down(&1, opts))
  end

  # ---- up direction (forward): INSERT catalog rows ----

  # A migration names the module of its day. A module that a framework suite replaced is that suite's resource now, so an old
  # migration still runs on a fresh database after the module is deleted (`Samen.Suite.Names`).
  defp sync_resource_up(resource, opts) do
    resource = Samen.Suite.Names.current(resource)
    only = Keyword.get(opts, :only)
    tam = Samen.Catalog.table(resource)

    flds =
      resource
      |> Samen.Catalog.fields()
      |> filter_fields(only)

    # tam_table row. When scoped to specific columns, keep the table entry on
    # rollback (its other columns may still exist) — reverse is a no-op.
    tam_down = if only, do: "SELECT 1", else: delete_tam_sql(tam)
    Ecto.Migration.execute(insert_tam_sql(tam), tam_down)

    # fld_field rows (reversible), one execute per column so a failure mid-way
    # still aborts the whole transaction.
    Enum.each(flds, fn fld ->
      Ecto.Migration.execute(
        insert_fld_sql(fld),
        delete_fld_sql(fld)
      )
    end)
  end

  # ---- down direction (explicit down/0 migrations): DELETE catalog rows ----

  defp sync_resource_down(resource, opts) do
    resource = Samen.Suite.Names.current(resource)
    only = Keyword.get(opts, :only)
    tam = Samen.Catalog.table(resource)

    flds =
      resource
      |> Samen.Catalog.fields()
      |> filter_fields(only)

    Enum.each(flds, fn fld ->
      Ecto.Migration.execute(delete_fld_sql(fld))
    end)

    unless only do
      Ecto.Migration.execute(delete_tam_sql(tam))
    end
  end

  defp filter_fields(fields, nil), do: fields

  defp filter_fields(fields, only) when is_list(only) do
    wanted = MapSet.new(Enum.map(only, &to_string/1))
    Enum.filter(fields, &(&1.logical_name in wanted))
  end

  # --- SQL builders. Values here come from module names / attribute names /
  # --- table names — all developer-controlled compile-time identifiers, not user
  # --- input — but we still single-quote-escape defensively.

  defp insert_tam_sql(%{table_name: t, resource: r}) do
    "INSERT INTO tam_table (tam_table_name, tam_resource) VALUES " <>
      "(#{q(t)}, #{q(r)}) ON CONFLICT (tam_table_name) DO NOTHING"
  end

  defp delete_tam_sql(%{table_name: t}) do
    "DELETE FROM tam_table WHERE tam_table_name = #{q(t)}"
  end

  defp insert_fld_sql(%{table_name: t, column_name: c, logical_name: l, type: ty}) do
    "INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type) VALUES " <>
      "(#{q(t)}, #{q(c)}, #{q(l)}, #{q(ty)}) ON CONFLICT (fld_table_name, fld_column_name) DO NOTHING"
  end

  defp delete_fld_sql(%{table_name: t, column_name: c}) do
    "DELETE FROM fld_field WHERE fld_table_name = #{q(t)} AND fld_column_name = #{q(c)}"
  end

  defp q(value) do
    escaped = value |> to_string() |> String.replace("'", "''")
    "'" <> escaped <> "'"
  end
end
