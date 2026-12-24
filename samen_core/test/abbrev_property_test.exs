defmodule Samen.AbbrevPropertyTest do
  @moduledoc """
  T1.1 property: for arbitrary attribute names, storage name == `abbrev <> "_" <>
  name`, and create/read via the *logical* name round-trips.

  Two properties:

    * **prefix property** — dynamically compile a resource with StreamData-generated
      attribute names and assert every attribute's `:source` is exactly
      `"<abbrev>_<name>"` while the logical name is untouched.
    * **round-trip property** — for arbitrary string values written to the logical
      fields of a persisted fixture, create then read-back returns the same values.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  require Ash.Query
  alias Ash.Resource.Info

  setup do
    # StreamData runs the property body in the test process, but Ash/Ecto may hand
    # work to pool processes; shared sandbox mode (safe under async: false) lets
    # them all see the same checked-out connection.
    Samen.TestSandbox.shared!(SamenCore.TestRepo)
    :ok
  end

  # A valid Elixir/Ash attribute name atom: lowercase letters/digits/underscore,
  # starting with a letter, not colliding with the injected core columns.
  @reserved ~w(id org_id inserted_at updated_at)a

  # ROOT-CAUSE FIX (issue #41): the generator's DOMAIN is "attribute names a samen
  # resource may legally declare", and there are two ways a `[a-z][a-z0-9_]*` atom
  # falls outside it. `@reserved` covers the first (a collision with an injected core
  # column). The second is PAN/CVC shape: `Samen.Transformers.NoPanColumns`
  # (lib/samen/transformers/no_pan_columns.ex:44) is wired into the BASE
  # `Samen.Extension`, so a resource declaring such an attribute does not compile — in
  # any host, in any plane, by design (ADR-038 §3.5 B5). `:cvv`, `:cvc`, `:pan`,
  # `:cvv2`, and compounds like `:cvc_i3jq6h` / `:cvv_e` (the two vectors this file
  # actually generated, at `--seed 342` and `--seed 1760`) are all reachable from
  # `[a-z][a-z0-9_]*`, so the prefix property was generating input the framework is
  # REQUIRED to refuse and reading the refusal as a failure of the abbrev prefix.
  #
  # The PAN/CVC half delegates to `Samen.Verifiers.NoPanColumns.pan_shaped?/1` — the
  # IDENTICAL function `Samen.Transformers.NoPanColumns.transform/1` calls (via
  # `violations/2`) — rather than restating the rule as a second literal list. One
  # classifier, so the generator's domain and the invariant can never drift: widening
  # or narrowing the no-PAN rule moves this generator with it, automatically.
  #
  # This is a generator-domain fix, not an exclusion of an inconvenient value and not
  # an assertion change: the `== :"pgn_<name>"` prefix assertions below are untouched,
  # and the refusal itself stays pinned — deterministically by the `:cvv` boundary test
  # at the bottom of this file, and independently by
  # `test/no_pan_columns_red_path_test.exs`'s own compile-refusal reds.
  #
  # The third way out is the vault-token sentinel: `Samen.Catalog.Transformers.MeaningDeclarations` refuses a resource whose
  # catalog meaning text carries the literal `vt_` (an attribute NAME is one: `:ct26vt_454`, which this property generated),
  # because the AI chokepoint refuses any metadata string containing it. The generator's domain asks the SAME predicate the
  # transformer calls (`Samen.AI.VtSentinel.in_string?/1`). The prefix assertions are untouched, and the refusal stays pinned
  # by the meaning-declaration tests.
  #
  # The fourth is `x_`, the prefix of an operator's own fields (`:x_8a`, which this property generated): a resource may not
  # declare such a name itself. The generator asks the predicate the refusal asks (`Samen.OperatorFields.name?/1`).
  defp legal_attr_name?(name) when is_atom(name) do
    name not in @reserved and
      not Samen.Verifiers.NoPanColumns.pan_shaped?(Atom.to_string(name)) and
      not Samen.AI.VtSentinel.in_string?(Atom.to_string(name)) and
      not Samen.OperatorFields.name?(name)
  end

  defp attr_name do
    gen all(
          first <- StreamData.string(?a..?z, length: 1),
          rest <- StreamData.string([?a..?z, ?0..?9, ?_..?_], min_length: 0, max_length: 10),
          name = String.to_atom(first <> rest),
          legal_attr_name?(name)
        ) do
      name
    end
  end

  # Fixed module name owning the registered "pgn" abbrev. We recompile it with
  # different attribute sets each run (purging between), so the registry sees the
  # same one-owner mapping every time — proving the *real* production path
  # (`use Samen.Resource` + registry + transformer) end to end, not just internals.
  @gen_module SamenCore.Support.PropGen

  property "every attribute's storage source is `<abbrev>_<name>`; logical name untouched" do
    check all(names <- StreamData.uniq_list_of(attr_name(), min_length: 1, max_length: 6),
              max_runs: 40) do
      attr_lines =
        names
        |> Enum.map(fn n -> "    attribute #{inspect(n)}, :string, public?: true" end)
        |> Enum.join("\n")

      # No data layer: the prefix property is pure compile-time introspection over
      # `attribute.source`; persistence is covered by the round-trip property below.
      # AshPostgres data layer (supports select) so VerifySelectedByDefault is
      # satisfied by the injected primary key. Introspecting `attribute.source`
      # never touches the DB, so the (unmigrated) table is irrelevant here.
      src = """
      defmodule #{inspect(@gen_module)} do
        use Samen.Resource,
          otp_app: :samen_core,
          domain: nil,
          validate_domain_inclusion?: false,
          data_layer: AshPostgres.DataLayer,
          abbrev: "pgn"

        postgres do
          table "pgn_gen"
          repo SamenCore.TestRepo
        end

        attributes do
      #{attr_lines}
        end
      end
      """

      # Purge the fixture module AND its derived Inspect protocol impl. Ash
      # resources define a per-module `Inspect.<Resource>` impl; recompiling the
      # fixture each run redefines that impl, which emits a "redefining module"
      # warning that `mix test --warnings-as-errors` treats as an error. Purging
      # the impl module too keeps the runtime-recompile loop warning-free.
      inspect_impl = Module.concat(Inspect, @gen_module)
      :code.purge(@gen_module)
      :code.delete(@gen_module)
      :code.purge(inspect_impl)
      :code.delete(inspect_impl)
      modules = Code.compile_string(src)
      assert Enum.any?(modules, fn {m, _bin} -> m == @gen_module end)

      sources = Map.new(Info.attributes(@gen_module), &{&1.name, &1.source})
      logical_names = Enum.map(Info.attributes(@gen_module), & &1.name)

      for name <- names do
        assert sources[name] == :"pgn_#{name}",
               "expected pgn_#{name}, got #{inspect(sources[name])}"

        assert name in logical_names
        refute :"pgn_#{name}" in logical_names
      end

      # Injected core columns are present and prefixed too.
      for core <- @reserved do
        assert sources[core] == :"pgn_#{core}"
      end
    end
  end

  # Pin a printable-string generator to values that survive the `:string` type's
  # write-time normalization (trim + empty→nil), so any round-trip difference is
  # attributable to the abbrev prefix mechanism under test, never to trimming.
  defp trim_stable(gen) do
    gen
    |> StreamData.map(&String.trim/1)
    |> StreamData.filter(&(&1 != ""), 200)
  end

  # Non-empty values: Ash's :string type coerces `""` to nil by default (a type
  # concern, not a storage-prefix concern), which is out of scope for this T1.1
  # property. The point here is that arbitrary values round-trip through the
  # *prefixed physical columns* via their logical names.
  #
  # ROOT-CAUSE FIX (T102, the T100 "1 of 15 properties" flake): the declared
  # `:string` type ALSO defaults `trim?: true` + `allow_empty?: false`
  # (deps/ash/lib/ash/type/string.ex:19-27 — "values are trimmed and empty values
  # are set to nil"). `String.trim/1` strips ALL Unicode whitespace, so a value
  # that is only-whitespace (StreamData once shrank to " ", a SIX-PER-EM
  # SPACE) or has leading/trailing whitespace is normalized on write and no longer
  # equals the raw input — the round-trip assertion then fails for a reason
  # unrelated to the abbrev PREFIX this property actually tests. `min_length: 1`
  # already guards the empty case; `trim_stable/1` completes that guard by pinning
  # the generated value to what the type stores (trim it, reject the ones that
  # trim to empty). Same class of fix as `min_length: 1`, not an assertion change —
  # the `==` round-trip assertions below are untouched.
  property "create/read round-trips via the logical name for arbitrary values" do
    check all(
            name <- trim_stable(StreamData.string(:printable, min_length: 1, max_length: 40)),
            label <- trim_stable(StreamData.string(:printable, min_length: 1, max_length: 40)),
            notes <- trim_stable(StreamData.string(:printable, min_length: 1, max_length: 200)),
            org_id = Ash.UUID.generate(),
            max_runs: 60
          ) do
      rec =
        SamenCore.Support.PropFixture
        |> Ash.Changeset.for_create(:create, %{
          org_id: org_id,
          name: name,
          label: label,
          notes: notes
        })
        |> Ash.create!()

      [read_back] =
        SamenCore.Support.PropFixture
        |> Ash.Query.filter(id == ^rec.id)
        |> Ash.Query.ensure_selected([:name, :label, :notes, :org_id])
        |> Ash.read!()

      assert read_back.name == name
      assert read_back.label == label
      assert read_back.notes == notes
      assert read_back.org_id == org_id
    end
  end

  # DETERMINISTIC regression for the T100 "1 of 15 properties" flake (T102): pins
  # BOTH sides of the trim boundary that the property's generator now respects, so
  # the flake can never silently return and the fix's premise stays honest.
  describe "T102 — string-normalization boundary the round-trip property depends on" do
    test "a trim-stable value round-trips byte-for-byte via the prefixed column" do
      org_id = Ash.UUID.generate()
      value = "gráce notes — vïa"

      rec =
        SamenCore.Support.PropFixture
        |> Ash.Changeset.for_create(:create, %{org_id: org_id, name: "n", label: "l", notes: value})
        |> Ash.create!()

      [read_back] =
        SamenCore.Support.PropFixture
        |> Ash.Query.filter(id == ^rec.id)
        |> Ash.Query.ensure_selected([:notes])
        |> Ash.read!()

      assert read_back.notes == value
    end

    test "the exact shrunk flake vector — a whitespace-only string (U+2006) — is normalized to nil by the :string type" do
      # This is INTENDED, documented Ash `:string` behaviour (trim? + allow_empty?
      # defaults, deps/ash/lib/ash/type/string.ex), NOT a substrate bug — which is
      # precisely why `trim_stable/1` excludes such values from the round-trip
      # generator. Asserting it here proves the exclusion is contract-correct.
      org_id = Ash.UUID.generate()

      rec =
        SamenCore.Support.PropFixture
        |> Ash.Changeset.for_create(:create, %{org_id: org_id, name: "n", label: "l", notes: " "})
        |> Ash.create!()

      [read_back] =
        SamenCore.Support.PropFixture
        |> Ash.Query.filter(id == ^rec.id)
        |> Ash.Query.ensure_selected([:notes])
        |> Ash.read!()

      assert read_back.notes == nil
    end
  end

  # DETERMINISTIC regression for issue #41, same shape as the T102 block above: pin
  # BOTH sides of the boundary the prefix property's generator now respects, so the
  # flake cannot silently return and the fix's premise stays honest.
  describe "issue #41 — the PAN/CVC boundary the prefix property's generator depends on" do
    test "the generator's own domain predicate refuses every PAN/CVC-shaped name, and admits ordinary ones" do
      # The names this file actually generated before the fix, plus the bare tokens
      # reachable from the same `[a-z][a-z0-9_]*` space. Each is outside the generator's
      # domain because the framework refuses it at COMPILE time, not because it is
      # inconvenient — `Samen.Verifiers.NoPanColumns.pan_shaped?/1` is the single
      # classifier both this generator and `Samen.Transformers.NoPanColumns` consult.
      for forbidden <- [:cvv, :cvc, :pan, :cvv2, :cvc2, :cvc_i3jq6h, :cvv_e, :card_number] do
        assert Samen.Verifiers.NoPanColumns.pan_shaped?(Atom.to_string(forbidden)),
               "#{inspect(forbidden)} must be PAN/CVC-shaped per the ONE classifier"

        refute legal_attr_name?(forbidden),
               "#{inspect(forbidden)} must be outside the prefix property's generator domain"
      end

      # ANTI-TAUTOLOGY control: the predicate discriminates — it does not simply reject
      # everything, and it does not reject the legitimate words a raw substring match on
      # "pan"/"card" would false-positive on (the reason the classifier is token-based).
      for legal <- [:a, :notes, :label, :expansion, :company, :medical_card_expiry, :last4] do
        assert legal_attr_name?(legal),
               "#{inspect(legal)} is a legal attribute name and must stay in the domain"
      end

      # The injected-core-column half of the domain is still enforced, unchanged.
      for core <- @reserved do
        refute legal_attr_name?(core)
      end
    end

    test "a name carrying the vault-token sentinel is outside the generator's domain (the catalog refuses it); ordinary ones stay" do
      # `:ct26vt_454` is the name the prefix property generated and `MeaningDeclarations` refused.
      for forbidden <- [:ct26vt_454, :vt_x, :a_vt_] do
        assert Samen.AI.VtSentinel.in_string?(Atom.to_string(forbidden))
        refute legal_attr_name?(forbidden), "#{inspect(forbidden)} must be outside the prefix property's generator domain"
      end

      for legal <- [:vt, :v_t, :avt, :notes, :event_type] do
        assert legal_attr_name?(legal), "#{inspect(legal)} carries no `vt_` and must stay in the domain"
      end
    end

    test "a name with the prefix of an operator's own field is outside the generator's domain; ordinary ones stay" do
      # `:x_8a` is the name the prefix property generated and the resource refused.
      for forbidden <- [:x_8a, :x_, :x_region] do
        assert Samen.OperatorFields.name?(forbidden)
        refute legal_attr_name?(forbidden), "#{inspect(forbidden)} must be outside the prefix property's generator domain"
      end

      for legal <- [:x, :xa, :ax_b, :notes] do
        assert legal_attr_name?(legal), "#{inspect(legal)} does not start with `x_` and must stay in the domain"
      end
    end
  end
end
