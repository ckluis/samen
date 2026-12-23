defmodule Samen.PiiClassify do
  @moduledoc """
  Scanner for the `pii_classify` verifier (plan C4; T1.8c; ADR-015 · G3).

  ## Default-deny for freeform content (ADR-015)

  A **freeform content** column (`:string`/`:ci_string`/`:text`, and `:date`) is
  flagged UNLESS it is baseline / vault-routed / `non_pii!`-cleared. The default
  flips from *flag-on-heuristic-hit* to **flag-unless-cleared** — the same
  default-deny the CDC projection enforces (`Samen.Cdc.Projection`). A benign-named
  freeform column with no seed value (`notes`, `status`, `owner_bio`) NO LONGER
  passes silently: it flags with a `freeform default-deny` reason, forcing a
  vault-route or a two-reviewer `non_pii!` clearance (ADR-015 §1, harden H-2).

  The two-axis heuristic still runs, but it is now **advisory** — it enriches the
  reason string (e.g. "identifier-shape name: :ssn matches a PII pattern") so the
  error message tells the reviewer WHY a column is likely genuine PII vs merely
  freeform. It is no longer the gate.

    1. **Identifier-shape name**: the column's logical name matches a known PII
       identifier pattern (`ssn`, `dob`, `mrn`, `cdl`, `tax_id`, `email`,
       `phone`, …). Match is substring-based — `:user_email` and
       `:email_address` both hit the `email` pattern.

    2. **PII-shaped seed/sample values**: the attribute's `:default` or
       `:constraints` carry a value that looks like an email address, an SSN,
       or a phone number.

  Only `:string`/`:ci_string`/`:date` freeform attributes are scanned; structural-
  safe types (uuid/enum/timestamp/number/bool) pass through (type-level
  classification is `Samen.Pii.Classification`'s job — they are never freeform).

  ## "New" semantics

  "New" means the column is NOT present in the committed `schema.dict.json`
  baseline. If no baseline file is found, ALL plain-typed columns on the resource
  are considered new (pre-existing reviewed columns do not re-flag).

  **The baseline does not cover an identifier-shaped name.** `schema.dict.json` is regenerated whenever the schema
  changes, so a clear-text `:email` would be in it one command later. A text or date column (or a list of them) whose
  name is one (`identifier_name?/1`) flags until it is vaulted or cleared, whatever the baseline says. The one exception
  is a registered blind index (`Samen.DerivedLinkable`), which holds a keyed hash.

  The verifier (`Mix.Tasks.Samen.Verify.PiiClassify`) loads the baseline; this
  module is pure: it receives the baseline set as a parameter.

  ## Override

  A column can be cleared in two ways:

    * Declare it in a `pii do … end` block as `pii_attribute` → vault-routed.
    * Register a `non_pii!` override via `Samen.NonPii.register/1` with DISTINCT
      second-reviewer metadata (`cleared_by != reviewed_by`). A self-review
      override (same author and reviewer) fails here and in `Samen.NonPii`.

  Both facts are checked via the runtime registry; the verifier calls this
  module after loading the registry.
  """

  alias Samen.Pii.Info, as: PiiInfo

  @typedoc "A flagged column with the reason(s) it was flagged."
  @type flag :: %{
          resource: module(),
          table_name: String.t(),
          column_name: String.t(),
          logical_name: atom(),
          type: term(),
          reasons: [String.t()]
        }

  @typedoc "A (table_name, column_name) pair from the baseline."
  @type baseline_set :: MapSet.t({String.t(), String.t()})

  # ---------------------------------------------------------------------------
  # Name patterns (substring match, lowercase)
  # ---------------------------------------------------------------------------

  # Exact-token or substring matches against the logical attribute name.
  # These are the identifiers named in the spec:
  # ssn · dob · mrn · cdl · tax_id · email · phone
  # plus a broader set of common PII field name fragments.
  @pii_name_tokens ~w(
    ssn
    dob
    mrn
    cdl
    tax_id
    taxid
    email
    phone
    mobile
    fax
    npi
    ein
    itin
    passport
    birthdate
    birth_date
    birth_year
    date_of_birth
    national_id
    national_insurance
    social_security
    driver_license
    drivers_license
    license_plate
    license_no
    license_num
    address
    street
    zipcode
    zip_code
    postal_code
    postcode
    ip_address
    mac_address
    device_id
    latitude
    longitude
    biometric
    salary
    income
    account_no
    account_num
    bank_account
    credit_card
    card_number
    routing_number
  )

  # ---------------------------------------------------------------------------
  # Value-shape patterns (for seeded/default values)
  #
  # The email/SSN/phone regexes live in `Samen.PiiValueShape` — the single shared
  # source of truth also used by the J2 runtime guard (`Samen.WideEvent`). This
  # module delegates to it rather than duplicating the regexes (Gate-2 F2.2).
  # ---------------------------------------------------------------------------

  alias Samen.PiiValueShape

  # ---------------------------------------------------------------------------
  # Main API
  # ---------------------------------------------------------------------------

  @doc """
  Scan a single resource module and return flagged columns.

  ## Parameters

    * `resource` — a compiled Ash resource module.
    * `baseline` — a `MapSet.t({table_name, column_name})` of columns that are
      already in the committed `schema.dict.json` baseline (not "new").
    * `registry_entries` — a list of `%Samen.NonPii.Entry{}` rows representing
      accepted `non_pii!` overrides (already cleared in the registry).

  ## Returns

  A list of `flag` maps — one per NEW freeform column that is neither baseline,
  vault-routed, NOR covered by a valid `non_pii!` override. Under default-deny
  EVERY such column flags (the heuristic only enriches the reason). An empty list
  means every freeform column on the resource is baseline / vaulted / cleared.
  """
  @spec scan_resource(module(), baseline_set(), [term()]) :: [flag()]
  def scan_resource(resource, baseline \\ MapSet.new(), registry_entries \\ []) do
    table = AshPostgres.DataLayer.Info.table(resource)
    vault_routed = vault_routed_names(resource)
    non_pii_cleared = non_pii_cleared_set(registry_entries, table)

    resource
    |> plain_string_or_date_attributes()
    |> Enum.reject(fn attr ->
      # Already in baseline → pre-existing reviewed column, skip — unless its name is an identifier's: regenerating the
      # baseline is not a review.
      col = to_string(attr.source || attr.name)
      MapSet.member?(baseline, {table, col}) and not identifier_name?(attr.name)
    end)
    |> Enum.reject(fn attr ->
      # Vault-routed (declared in pii do block) → cleared.
      MapSet.member?(vault_routed, attr.name)
    end)
    |> Enum.reject(fn attr ->
      # Has a valid non_pii! override (with distinct reviewer).
      col = to_string(attr.source || attr.name)
      MapSet.member?(non_pii_cleared, col)
    end)
    |> Enum.map(fn attr ->
      col = to_string(attr.source || attr.name)

      # DEFAULT-DENY (ADR-015 §2): a freeform column that survived the baseline /
      # vault-routed / non_pii!-cleared rejections above is flagged unconditionally.
      # The two-axis heuristic is advisory — it only enriches the reason string.
      %{
        resource: resource,
        table_name: table,
        column_name: col,
        logical_name: attr.name,
        type: attr.type,
        reasons: flag_reasons(attr, MapSet.member?(baseline, {table, col}))
      }
    end)
  end

  @doc """
  Scan a list of resource modules and return all flagged columns.

  The verifier calls this after loading the baseline and registry.
  """
  @spec scan_resources([module()], baseline_set(), [term()]) :: [flag()]
  def scan_resources(resources, baseline \\ MapSet.new(), registry_entries \\ []) do
    Enum.flat_map(resources, &scan_resource(&1, baseline, registry_entries))
  end

  @doc """
  Check if a logical name (atom or string) matches a PII identifier pattern.

  True if any of the PII name tokens is a substring of the downcased name.
  """
  @spec pii_name?(atom() | String.t()) :: boolean()
  def pii_name?(name) do
    str = name |> to_string() |> String.downcase()
    Enum.any?(@pii_name_tokens, fn token -> String.contains?(str, token) end)
  end

  # In these a short token is met by chance ("ein" in "reinstated", "itin" in "waiting"), so it must be a whole word.
  @short_tokens Enum.filter(@pii_name_tokens, &(String.length(&1) <= 4))
  @long_tokens @pii_name_tokens -- @short_tokens

  @doc """
  Is this the name of an identifier, strictly enough to overrule the baseline? Like `pii_name?/1`, but a token of up to four
  letters (`ssn`, `dob`, `ein`) must be a whole word of the name, and a registered blind index is not one.
  """
  @spec identifier_name?(atom() | String.t()) :: boolean()
  def identifier_name?(name) do
    str = name |> to_string() |> String.downcase()
    words = String.split(str, "_")

    not Samen.DerivedLinkable.registered?(str) and
      (Enum.any?(@long_tokens, &String.contains?(str, &1)) or Enum.any?(@short_tokens, &(&1 in words)))
  end

  @doc """
  Check if a string value looks like a PII-shaped value (email, SSN, phone).

  Returns `{true, :email | :ssn | :phone}` on a hit, `{false, nil}` otherwise.
  """
  @spec pii_shaped_value?(String.t()) :: {boolean(), atom() | nil}
  def pii_shaped_value?(value), do: PiiValueShape.classify_value(value)

  @doc """
  Load the committed `schema.dict.json` baseline as a `baseline_set`.

  Returns an empty set if the file does not exist (so all columns are treated
  as new).
  """
  @spec load_baseline(String.t()) :: baseline_set()
  def load_baseline(path \\ "schema.dict.json") do
    if File.exists?(path) do
      path
      |> File.read!()
      |> Jason.decode!()
      |> extract_baseline_pairs()
    else
      MapSet.new()
    end
  end

  @doc """
  Format a flag for human-readable output.
  """
  @spec format_flag(flag()) :: String.t()
  def format_flag(%{} = flag) do
    reasons_str = Enum.join(flag.reasons, "; ")

    "likely-PII column: #{flag.table_name}.#{flag.column_name} " <>
      "(#{flag.resource |> inspect()}, logical :#{flag.logical_name}, " <>
      "type: #{inspect(flag.type)}) — #{reasons_str}"
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Attributes whose type is :string / Ash.Type.String or :date / Ash.Type.Date.
  # These are the "plain-typed string/date columns" the spec names.
  defp plain_string_or_date_attributes(resource) do
    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.filter(fn attr ->
      # A list of texts or dates is scanned for its name only (`emails: {:array, :string}`).
      case attr.type do
        {:array, inner} -> text_or_date?(inner) and identifier_name?(attr.name)
        type -> text_or_date?(type)
      end
    end)
    # Exclude the injected id/org_id/timestamps (they are non-PII by nature and
    # already in the baseline if the resource existed before). We do not
    # explicitly exclude them — the baseline check handles pre-existing columns;
    # name-pattern check does not match "id", "org_id", "inserted_at", or
    # "updated_at", so they never flag. Keeping the filter simple is safer.
  end

  defp text_or_date?(type) do
    resolve_type(type) in [Ash.Type.String, Ash.Type.CiString, Ash.Type.Date] or type in [:string, :ci_string, :date]
  end

  # Compute the set of logical attribute names that are vault-routed.
  defp vault_routed_names(resource) do
    resource
    |> PiiInfo.pii_attributes()
    |> Enum.map(& &1.name)
    |> MapSet.new()
  end

  # Build a set of physical column names cleared by valid non_pii! overrides
  # (distinct reviewer enforced).
  defp non_pii_cleared_set(registry_entries, table_name) do
    registry_entries
    |> Enum.filter(fn e ->
      e.table_name == table_name and e.cleared_by != e.reviewed_by
    end)
    |> Enum.map(& &1.column_name)
    |> MapSet.new()
  end

  # Compute the flag reasons for a freeform attribute. Under default-deny (ADR-015)
  # the base reason ALWAYS applies (the column is freeform + uncleared); the
  # heuristic axes are appended as advisory enrichment when they hit, so the error
  # message distinguishes "likely genuine PII by name/value" from "merely freeform".
  defp flag_reasons(attr, in_baseline?) do
    default_deny_reason =
      "freeform content column :#{attr.name} (type #{inspect(attr.type)}) is " <>
        "default-denied: excluded from the CDC/aggregate projection unless " <>
        "vault-routed (pii_attribute) or cleared via a two-reviewer non_pii! override"

    name_reasons =
      if pii_name?(attr.name) do
        ["identifier-shape name: :#{attr.name} matches a PII pattern"]
      else
        []
      end

    baseline_reasons =
      if in_baseline? do
        [
          "it is in schema.dict.json, which does not clear a column with an identifier's name: route it through the vault " <>
            "(pii_attribute, a pii_<abbrev>_ column) or have two people clear it with Samen.NonPii.register/1"
        ]
      else
        []
      end

    value_reasons = value_shape_reasons(attr)

    [default_deny_reason] ++ name_reasons ++ baseline_reasons ++ value_reasons
  end

  # Inspect default values / constraints for PII-shaped sample values.
  defp value_shape_reasons(attr) do
    candidate_values = extract_sample_values(attr)

    Enum.flat_map(candidate_values, fn val ->
      case pii_shaped_value?(val) do
        {true, shape} ->
          ["PII-shaped #{shape} sample value: #{inspect(String.slice(val, 0, 40))}"]

        _ ->
          []
      end
    end)
  end

  # Extract string values from an attribute's default and constraints that could
  # be sample/seed data.
  defp extract_sample_values(attr) do
    default_vals =
      case attr.default do
        v when is_binary(v) -> [v]
        _ -> []
      end

    constraint_vals = extract_constraint_values(attr.constraints)

    default_vals ++ constraint_vals
  end

  # Pull candidate string values from Ash constraint lists.
  defp extract_constraint_values(nil), do: []
  defp extract_constraint_values([]), do: []

  defp extract_constraint_values(constraints) when is_list(constraints) do
    constraints
    |> Enum.flat_map(fn
      {_key, v} when is_binary(v) -> [v]
      {_key, list} when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end)
  end

  defp extract_constraint_values(_), do: []

  # Resolve a short Ash type atom to the full module.
  defp resolve_type(type) when is_atom(type) do
    try do
      Ash.Type.get_type(type)
    rescue
      _ -> type
    end
  end

  defp resolve_type(type), do: type

  # Extract (table_name, column_name) pairs from the schema.dict.json structure.
  defp extract_baseline_pairs(%{"tables" => tables}) when is_list(tables) do
    Enum.flat_map(tables, fn
      %{"table_name" => tbl, "fields" => fields} when is_list(fields) ->
        Enum.map(fields, fn
          %{"column_name" => col} -> {tbl, col}
          _ -> nil
        end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end)
    |> MapSet.new()
  end

  defp extract_baseline_pairs(_), do: MapSet.new()
end
