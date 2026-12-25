defmodule Samen.Gen.ProbeAbbrev do
  @moduledoc """
  Collision-checked, deterministic app-identity derivation for the three `ci.sh` gen probes
  (`priv/gen_post_probe.exs`, `priv/gen_app_flagship_probe.exs`,
  `priv/gen_app_deploy_probe.exs`).

  ## Why this exists (the determinism carry)

  Each probe generates a throwaway scratch app whose abbrevs are written into (and then
  restored from) the committed `priv/abbrev_registry.json`. The abbrevs used to be derived
  from `System.unique_integer/1` mapped onto the fixed `j*` prefix family, with a couple of
  **hand-remapped** known collisions (`jwh` vs the primitives Webhook abbrev, `jfl`/`jfk`
  vs billing). That is fragile *by construction*: the `j*` families
  (`primitives` → `jnt/jnp/jfl/jsh/jwh/jff`, `operator` → `jo*/jp*/jq*`) depend only on the
  first prefix letter, so the moment the committed registry grows a `j*`/`*wh`/`*z` abbrev,
  NO choice of the derived letters can avoid it and `Gen.reserve_abbrevs!/1` fails the probe
  — a non-deterministic `ci.sh` flake. It was hand-de-flaked twice; this module encodes the
  de-flake as infra.

  ## The guarantee

  `app_identity/4` derives a `{module, prefix, abbrev}` (plus an optional second
  `resource_abbrev`) whose **entire** derived reserved set — billing + aggregate + the
  authored resource + the web `Primitives`/`Operator` families — is checked against the
  loaded registry (`Samen.AbbrevRegistry.load/0`, the flattened global collision oracle)
  **and** is internally distinct, and it advances deterministically to the next candidate on
  any collision. Because the whole family (both prefix letters included) is searched — not a
  fixed `j*` space — it can NEVER collide with the committed registry regardless of how the
  registry grows. The search STARTS from a `seed`-derived candidate and advances in a fixed order, so it is
  collision-proof against the REGISTRY by construction, not by the "`j*` is unowned" assumption.

  ## The seed is NOT fresh per run (and why `probe_base/2` exists)

  The probes pass `System.unique_integer([:positive])` as the seed. In a fresh VM that is
  nearly the same small number every run (measured: 1316, 1317), so with the same registry
  every run — in every checkout — derives the SAME identity, hence the same OTP app name and
  the same database (`genflag_ea_test`). Two checkouts running a probe at once then dropped
  and recreated each other's database (`ghost table: ico_record`). Distinctness BETWEEN
  checkouts therefore comes from the app NAME, not the seed: `probe_base/2` folds
  `SAMEN_TEST_DB_SUFFIX` into the base through an injective, letters-only encoding, and
  `free_port/4` moves a probe's HTTP ports off any port already bound.

  The ultimate gate is unchanged: the probe still calls `Gen.validate!/1` (→
  `Gen.validate_against!/2`) and `Gen.reserve_abbrevs!/1`; this module only guarantees those
  never raise on a collision.
  """

  alias Samen.Gen.App

  @space 26 * 26 * 26

  # Postgres truncates identifiers at 63 bytes. The longest database name derived from a probe's
  # OTP app is `<otp_app>_test_scratch_flagprod_<unique_integer>` (flagship probe).
  @longest_db_suffix "_test_scratch_flagprod_"
  @max_integer_digits 12
  @max_otp_app_length 63 - byte_size(@longest_db_suffix) - @max_integer_digits

  @doc """
  The module-name stem a probe passes to `app_identity/4`, made distinct per checkout.

  `suffix` is the checkout's `SAMEN_TEST_DB_SUFFIX` (default: read from the environment; unset
  is the empty suffix). The empty suffix returns `base` unchanged (`"Genflag"`). A non-empty
  suffix is appended as two LOWERCASE letters per byte (`a`..`p` for the high and low nibble),
  so the result is letters-only (a valid module stem and a valid OTP app / database name), the
  mapping is injective (every byte is exactly two letters, so distinct suffixes give distinct
  bases, and a non-empty one never equals the empty one), and `Macro.underscore/1` of the final
  module (`GenflagfafbcEA` -> `genflagfafbc_ea`) adds no extra word breaks.

  Raises when the longest database name derived from the result would exceed Postgres's
  63-byte limit.
  """
  @spec probe_base(String.t(), String.t() | nil) :: String.t()
  def probe_base(base, suffix \\ System.get_env("SAMEN_TEST_DB_SUFFIX"))
      when is_binary(base) do
    encoded = for <<b <- suffix || "">>, into: "", do: <<?a + div(b, 16), ?a + rem(b, 16)>>
    result = base <> encoded
    # <otp_app> = lowercased base + "_" + the 2-letter prefix
    otp_app_length = byte_size(result) + 3

    if otp_app_length > @max_otp_app_length do
      raise ArgumentError,
            "Samen.Gen.ProbeAbbrev.probe_base: SAMEN_TEST_DB_SUFFIX #{inspect(suffix)} is too long for " <>
              "the #{inspect(base)} probe: its OTP app name would be #{otp_app_length} bytes and the " <>
              "longest database derived from it (`<app>#{@longest_db_suffix}<n>`) would pass Postgres's " <>
              "63-byte limit (the app name may be at most #{@max_otp_app_length} bytes; each suffix " <>
              "byte costs 2). Use a shorter suffix."
    end

    result
  end

  @doc """
  The first HTTP port at or after `start` (wrapping inside `[range_base, range_base + span)`) such
  that `port + offset` is bindable on 127.0.0.1 for every offset in `offsets`. A probe's ports
  used to be `range_base + rem(unique_integer, span)`, and `unique_integer` is nearly the same in
  every fresh VM, so two checkouts picked the same port. This checks the ports are FREE when
  chosen; it cannot reserve them (another probe may take one between this check and the bind, which
  fails loudly with `eaddrinuse`, never silently).
  """
  @spec free_port(integer(), integer(), pos_integer(), [integer()]) :: integer()
  def free_port(start, range_base, span, offsets \\ [0]) do
    0..(span - 1)
    |> Enum.map(fn i -> range_base + rem(start - range_base + i, span) end)
    |> Enum.find(fn port -> Enum.all?(offsets, &port_free?(port + &1)) end) ||
      raise "Samen.Gen.ProbeAbbrev.free_port: no free port in #{range_base}..#{range_base + span - 1} " <>
              "with offsets #{inspect(offsets)}"
  end

  defp port_free?(port) do
    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}, reuseaddr: false) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  @doc """
  Advance a candidate 3-letter-lowercase abbrev to the next abbrev NOT present in `taken`,
  scanning the 3-letter space in odometer order (last letter fastest, wrapping `zzz → aaa`).
  Returns the first clear abbrev — the candidate itself when it is already clear.

  `taken` is any enumerable of abbrev strings. Pure (no IO), total over the whole
  17,576-abbrev space, and raises only if EVERY abbrev is taken (impossible in practice —
  the registry is a few hundred entries). This is the testable core of the collision check.
  """
  @spec next_clear_abbrev(String.t(), Enumerable.t()) :: String.t()
  def next_clear_abbrev(<<_, _, _>> = candidate, taken) do
    taken_set = MapSet.new(taken)
    scan_clear(abbrev_to_int(candidate), taken_set, 0)
  end

  defp scan_clear(_i, _taken, tries) when tries >= @space do
    raise "Samen.Gen.ProbeAbbrev: the entire 3-letter abbrev space is exhausted — the " <>
            "committed registry cannot possibly own all 17,576 abbrevs."
  end

  defp scan_clear(i, taken, tries) do
    abbrev = int_to_abbrev(rem(i, @space))

    if MapSet.member?(taken, abbrev) do
      scan_clear(i + 1, taken, tries + 1)
    else
      abbrev
    end
  end

  @doc """
  Derive a collision-free generation identity for a probe app.

  Arguments:

    * `base` — the module-name stem (e.g. `"Genflag"`); the chosen prefix is appended
      upper-cased so distinct prefixes yield distinct module names (same shape the probes
      used before: `"Genflag" <> "KB"`).
    * `shape_opts` — the `build_spec/1` options that determine the derived family
      SHAPE (`:web`, `:api`, `:modules`, `:deploy`, `:port`, `:target`) — everything EXCEPT
      `:module`/`:prefix`/`:abbrev`, which this function supplies. `web: true` is what pulls
      in the Primitives/Operator families.
    * `registry` — the collision oracle, a `%{abbrev => owner}` map
      (`Samen.AbbrevRegistry.load/0`).
    * `seed` — an integer (a `System.unique_integer([:positive])`) that seeds the search
      START; the search then advances deterministically. It is NOT fresh per run (see the
      moduledoc): per-checkout distinctness comes from `probe_base/2` on `base`.

  Options:

    * `:extra_resource?` (default `false`) — also derive a second, distinct `resource_abbrev`
      (for the post-app probe, which reserves a `gen.resource` abbrev on top of the app's
      own set).

  Returns `%{module: ..., prefix: ..., abbrev: ...}` (plus `:resource_abbrev` when
  `extra_resource?: true`). The returned identity is GUARANTEED to make
  `App.validate_against!/2` pass against `registry`: the whole derived reserved set is clear of it and of the framework's names
  and internally distinct, and any extra `resource_abbrev` is clear of the registry, the
  family AND the app abbrev.
  """
  @spec app_identity(String.t(), keyword(), map(), integer(), keyword()) :: %{
          required(:module) => String.t(),
          required(:prefix) => String.t(),
          required(:abbrev) => String.t(),
          optional(:resource_abbrev) => String.t()
        }
  def app_identity(base, shape_opts, registry, seed, opts \\ [])
      when is_binary(base) and is_map(registry) and is_integer(seed) do
    extra_resource? = Keyword.get(opts, :extra_resource?, false)

    registry_keys = MapSet.new(Map.keys(registry) ++ Samen.Abbrev.Framework.closed())

    # 1. A prefix whose derived family (billing + aggregate + primitives + operator) is
    #    registry-clear AND internally distinct. Searched over the WHOLE 2-letter space
    #    starting at the seed, so no fixed-`j*` assumption survives.
    {prefix, family} = clear_prefix(base, shape_opts, registry_keys, seed)

    taken_family = MapSet.union(registry_keys, MapSet.new(family))

    # 2. The authored-resource abbrev: clear of the registry AND the prefix family.
    app_abbrev = next_clear_abbrev(int_to_abbrev(seed), taken_family)

    identity = %{
      module: base <> String.upcase(prefix),
      prefix: prefix,
      abbrev: app_abbrev
    }

    if extra_resource? do
      # 3. The second (gen.resource) abbrev: clear of the registry, the family AND the app
      #    abbrev — mutually distinct within this probe's in-flight set.
      taken_all = MapSet.put(taken_family, app_abbrev)
      resource_abbrev = next_clear_abbrev(int_to_abbrev(seed + 1), taken_all)
      Map.put(identity, :resource_abbrev, resource_abbrev)
    else
      identity
    end
  end

  # Scan the 2-letter prefix space (from the seed) for a prefix whose derived family is
  # registry-clear and internally distinct. Returns `{prefix, family_abbrevs}`.
  defp clear_prefix(base, shape_opts, registry_keys, seed) do
    start = rem(seed, 26 * 26)
    scan_prefix(base, shape_opts, registry_keys, start, 0)
  end

  defp scan_prefix(_base, _shape, _keys, _i, tries) when tries >= 26 * 26 do
    raise "Samen.Gen.ProbeAbbrev: no 2-letter prefix has a registry-clear derived family — " <>
            "the committed registry cannot possibly saturate all 676 prefix families."
  end

  defp scan_prefix(base, shape_opts, registry_keys, i, tries) do
    prefix = int_to_prefix(rem(i, 26 * 26))
    family = derived_family(base, shape_opts, prefix)

    internally_distinct? = family == Enum.uniq(family)
    registry_clear? = not Enum.any?(family, &MapSet.member?(registry_keys, &1))

    if internally_distinct? and registry_clear? do
      {prefix, family}
    else
      scan_prefix(base, shape_opts, registry_keys, i + 1, tries + 1)
    end
  end

  # The prefix-derived family = every reserved abbrev EXCEPT the authored resource's own
  # (identified by owner, robust to any prefix — never by value). Built through the SAME
  # `App.reserved_pairs/1` the reservation + validation use, so there is one source of truth.
  defp derived_family(base, shape_opts, prefix) do
    spec =
      shape_opts
      |> Keyword.put(:module, base)
      |> Keyword.put(:prefix, prefix)
      # Placeholder authored-resource abbrev; excluded from the family by owner below.
      |> Keyword.put(:abbrev, "zzz")
      |> App.build_spec()

    spec
    |> App.reserved_pairs()
    |> Enum.reject(fn {_abbrev, owner} -> owner == spec.resource_module end)
    |> Enum.map(&elem(&1, 0))
  end

  # --- deterministic base-26 codecs ------------------------------------------------------
  defp int_to_abbrev(n) do
    n = Integer.mod(n, @space)
    <<?a + div(n, 26 * 26), ?a + rem(div(n, 26), 26), ?a + rem(n, 26)>>
  end

  defp abbrev_to_int(<<a, b, c>>), do: (a - ?a) * 26 * 26 + (b - ?a) * 26 + (c - ?a)

  defp int_to_prefix(n) do
    n = Integer.mod(n, 26 * 26)
    <<?a + div(n, 26), ?a + rem(n, 26)>>
  end
end
