defmodule Samen.Info do
  @moduledoc """
  Introspection surface for the `samen do … end` section (S0.2 note F4).

  Reads the resource's abbrev back through Spark's normal extension surface, so
  the catalog, verifiers, and LLM-grounding artifacts all query it uniformly
  rather than reaching into module attributes.
  """

  @doc """
  Returns the resource's declared abbrev as a string, or `nil` if none is set.

  Reads from the `samen` DSL section (the first-class source of truth). Prefer
  `fetch_abbrev!/1` where a missing abbrev is a hard error.
  """
  @spec abbrev(Spark.Dsl.t() | module()) :: String.t() | nil
  def abbrev(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :abbrev, nil)
  end

  @doc """
  Returns whether the resource opted into the soft-delete substrate
  (`use Samen.Resource, archivable: true` / `samen do archivable true end`).

  This is the introspection surface T37's catalog-driven adoption probe (ADR-040
  §5.9) reads to assert every rostered-archivable resource carries the capability
  and every exclusion does not.
  """
  @spec archivable?(Spark.Dsl.t() | module()) :: boolean()
  def archivable?(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :archivable, false) == true
  end

  @doc """
  Returns whether the resource opted into the E7 audit-on-write substrate
  (`use Samen.Resource, versioned: true` / `samen do versioned true end`, ADR-040 §6).

  This is the introspection surface the change-log adoption probe reads to assert
  every `versioned` resource carries a generated `<Resource>.Version` and every
  non-opted resource writes none.
  """
  @spec versioned?(Spark.Dsl.t() | module()) :: boolean()
  def versioned?(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :versioned, false) == true
  end

  @doc """
  Returns the `change_tracking_mode` a `versioned` resource runs
  (`:changes_only` default, or `:snapshot`; ADR-040 §6.3(5)). Meaningful only when
  `versioned?/1` is true.
  """
  @spec versioned_mode(Spark.Dsl.t() | module()) :: :changes_only | :snapshot
  def versioned_mode(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :versioned_mode, :changes_only)
  end

  @doc """
  Returns the resource's DECLARED embeddable fields (ADR-043 §7.2, D3/T67) — the logical
  attribute names whose plain-text values may enter vector space for semantic search.

  Deny-by-default: `[]` unless the resource declared `embeddable [...]` (usually via
  `use Samen.Resource, embeddable: [:notes]`). A vault-routed (🔒) field can never appear
  here — `Samen.Verifiers.EmbeddableNoPii` fails the build if one is declared embeddable, and
  the `ai_prompt_masking` verifier's (b) cross-check is the ci.sh backstop. This is the source
  of truth the base macro's injected `embeddable_fields/0` seam reads, and the
  `Samen.AI.Embeddings` plane consults to decide what to embed.
  """
  @spec embeddable_fields(Spark.Dsl.t() | module()) :: [atom()]
  def embeddable_fields(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :embeddable, [])
  end

  @doc """
  Is the resource framework-internal (`use Samen.Resource, internal: true`)? Such a resource is kernel-written and
  admin-read through its own policies, so it is never an MCP tool (`Samen.AI.Mcp.Tools`). `false` for every other resource.
  """
  @spec internal?(Spark.Dsl.t() | module()) :: boolean()
  def internal?(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :internal, false) == true
  end

  @doc "Whether the app lists the resource as one whose events start and wake workflows (`Samen.Automation.EventSources`)."
  @spec sends_events?(Spark.Dsl.t() | module()) :: boolean()
  def sends_events?(resource), do: Spark.Dsl.Extension.get_opt(resource, [:samen], :sends_events, false) == true

  @doc """
  Does the framework's own code declare the resource (`use Samen.Resource, framework: true`), or the history table of one it
  declares? `false` for a resource an app wrote. `Samen.Catalog.Synonyms` lets the app's own names win over the framework's words.
  """
  @spec framework?(module()) :: boolean()
  def framework?(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :framework, false) == true or
      (function_exported?(resource, :version_source_resource, 0) and framework?(resource.version_source_resource()))
  end

  @doc "The write actions a framework resource opens below the member role, each with its reason (`Samen.Transformers.SuiteWriteRights`)."
  @spec open_writes(Spark.Dsl.t() | module()) :: [{atom(), String.t()}]
  def open_writes(resource), do: Spark.Dsl.Extension.get_opt(resource, [:samen], :open_writes, [])

  @doc "The lowest role that reads a framework resource (`Samen.Transformers.SuiteReadRights`)."
  @spec read_role(Spark.Dsl.t() | module()) :: :viewer | :member
  def read_role(resource), do: Spark.Dsl.Extension.get_opt(resource, [:samen], :read_role, :viewer)

  @doc "The reads and generic actions a framework resource opens to an actor without a role, each with its reason."
  @spec open_reads(Spark.Dsl.t() | module()) :: [{atom(), String.t()}]
  def open_reads(resource), do: Spark.Dsl.Extension.get_opt(resource, [:samen], :open_reads, [])

  @doc "Whether the table belongs to the operator plane, so that no person of an organization reaches it (the fleet's tables)."
  @spec operator_plane?(Spark.Dsl.t() | module()) :: boolean()
  def operator_plane?(resource), do: Spark.Dsl.Extension.get_opt(resource, [:samen], :operator_plane, false) == true

  @doc """
  The state fields of a resource, each with the actions that may take it as input. `archived_at` of an archivable one is
  always among them: the archive and restore actions set it (`Samen.Transformers.SuiteWriteRights`).
  """
  @spec owned_fields(Spark.Dsl.t() | module()) :: [{atom(), [atom()]}]
  def owned_fields(resource) do
    declared = Spark.Dsl.Extension.get_opt(resource, [:samen], :owned_fields, [])
    if archivable?(resource), do: Keyword.put_new(declared, :archived_at, []), else: declared
  end

  @doc "The fields the operator's config added to the resource (`Samen.OperatorFields`), in the declared order."
  @spec operator_fields(Spark.Dsl.t() | module()) :: [Samen.OperatorFields.field()]
  def operator_fields(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :operator_fields, [])
  end

  @doc """
  The logical attribute the resource's default keyset list page sorts by, or `nil`
  (`id`-only) — the `samen` section's `keyset_sort` (ARCH-4, `Samen.Indexing`).
  """
  @spec keyset_sort(Spark.Dsl.t() | module()) :: atom() | nil
  def keyset_sort(resource) do
    Spark.Dsl.Extension.get_opt(resource, [:samen], :keyset_sort, nil)
  end
end
