defmodule Samen.VaultDerivedUnsortableTest do
  @moduledoc """
  A public aggregate or expression calculation derives a value from other fields, so it is a sort or filter key of its
  own. When the field it derives from is vault-routed, it declares `sortable?: false` and `filterable?: false`, or the
  resource does not compile.

  Each case compiles a throwaway resource (`Subject`, abbrev `vdu`) with `Code.compile_string/1` and purges it. A Spark
  verifier reports through the compiler (a warning that `--warnings-as-errors`, which CI compiles with, turns into a
  failed build), so a case reads what the compile wrote to stderr. The
  positive controls compile the same shape over a field stored in clear, and over a vault-routed field with both flags
  declared, so a failure is about the field and the flags, not about the fixture.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @subject SamenCore.Support.VaultDerivedFixture.Subject

  defp source(body, extra) do
    """
    defmodule SamenCore.Support.VaultDerivedFixture.Subject do
      use Samen.Resource,
        otp_app: :samen_core,
        domain: nil,
        validate_domain_inclusion?: false,
        data_layer: AshPostgres.DataLayer,
        abbrev: "vdu"

      postgres do
        table "vdu_subject"
        repo SamenCore.TestRepo
      end

      attributes do
        attribute :label, :string, public?: true
      end

      relationships do
        belongs_to :patient, SamenCore.Support.Clinical.Patient do
          public? true
          attribute_type :uuid
        end

        belongs_to :ghost, SamenCore.Support.VaultDerivedFixture.NotCompiled do
          public? true
          attribute_type :uuid
        end
      end

      actions do
        defaults [:read, :destroy, create: :*, update: :*]
      end

      #{extra}

      #{body}
    end
    """
  end

  # The resource and the `Inspect` implementation `Ash.Resource` generates for it.
  defp purge do
    for module <- [@subject, Module.concat(Inspect, @subject)] do
      :code.purge(module)
      :code.delete(module)
    end
  end

  @own_pii "pii do\n vault :pii_note\n pii_attribute :note, :string, vault: :pii_note\n end"

  defp compile!(body, extra) do
    purge()
    Code.compile_string(source(body, extra))
  after
    purge()
  end

  # What the compile of `body` wrote to stderr, after checking the module was built.
  defp compile_report(body, extra) do
    capture_io(:stderr, fn ->
      modules = compile!(body, extra)
      send(self(), {:modules, modules})
    end)
    |> tap(fn _ ->
      assert_received {:modules, modules}
      assert Enum.any?(modules, fn {module, _binary} -> module == @subject end)
    end)
  end

  defp assert_clean(body, extra \\ ""), do: assert(compile_report(body, extra) == "")

  # The destination is not a compiled resource, so the compiler reports its own error; this verifier judges nothing.
  defp assert_not_judged(body) do
    report = compile_report(body, "")
    refute report =~ "stored in clear"
    refute report =~ "sortable? false"
  end

  defp assert_refused(body, name, extra \\ "") do
    report = compile_report(body, extra)
    assert report =~ "#{name}"
    assert report =~ "sortable? false"
    assert report =~ "filterable? false"
  end

  defp aggregate(field, opts \\ "", path \\ :patient) do
    """
    aggregates do
      first :derived_value, #{inspect(path)}, #{inspect(field)} do
        public? true
        #{opts}
      end
    end
    """
  end

  defp calculation(expr, opts \\ "") do
    """
    calculations do
      calculate :derived_value, :string, expr(#{expr}) do
        public? true
        #{opts}
      end
    end
    """
  end

  @both_flags "sortable? false\nfilterable? false"

  describe "a public aggregate over a vault-routed field" do
    test "does not compile without both flags" do
      for opts <- ["", "sortable? false", "filterable? false"] do
        assert_refused(aggregate(:mrn, opts), "derived_value")
      end
    end

    test "compiles with sortable? false and filterable? false" do
      assert_clean(aggregate(:mrn, @both_flags))
    end

    test "over a field stored in clear compiles with no flags" do
      assert_clean(aggregate(:job_title))
    end

    test "reached through a two-step relationship path does not compile without both flags" do
      assert_refused(aggregate(:full_name, "", [:patient, :primary_provider]), "derived_value")
      assert_clean(aggregate(:full_name, @both_flags, [:patient, :primary_provider]))
      assert_clean(aggregate(:job_title, "", [:patient, :primary_provider]))
    end

    test "over a destination that is not compiled is not judged" do
      assert_not_judged(aggregate(:mrn, "", :ghost))
    end

    test "that is not public compiles with no flags" do
      body = String.replace(aggregate(:mrn), "public? true", "public? false")
      assert_clean(body)
    end
  end

  describe "a public expression calculation over a vault-routed field" do
    test "does not compile without both flags" do
      for opts <- ["", "sortable? false", "filterable? false"] do
        assert_refused(calculation("patient.mrn", opts), "derived_value")
      end
    end

    test "compiles with sortable? false and filterable? false" do
      assert_clean(calculation("patient.mrn", @both_flags))
    end

    test "over a vault-routed field of its own resource does not compile without both flags" do
      assert_refused(calculation("note", ""), "derived_value", @own_pii)
      assert_refused(calculation("label <> note", "sortable? false"), "derived_value", @own_pii)
      assert_clean(calculation("note", @both_flags), @own_pii)
      assert_clean(calculation("label"), @own_pii)
    end

    test "through a two-step relationship path does not compile without both flags" do
      assert_refused(calculation("patient.primary_provider.full_name", ""), "derived_value")
      assert_clean(calculation("patient.primary_provider.full_name", @both_flags))
      assert_clean(calculation("patient.primary_provider.job_title"))
    end

    test "through a destination that is not compiled is not judged" do
      assert_not_judged(calculation("ghost.mrn"))
    end

    test "over fields stored in clear compiles with no flags" do
      assert_clean(calculation("label <> patient.job_title"))
    end
  end

  describe "the detection is pure" do
    test "a vault-routed field flags and a clear field does not" do
      alias Samen.Verifiers.VaultDerivedUnsortable, as: V
      assert V.offending?(%{public?: true, sortable?: true, filterable?: true}, true)
      assert V.offending?(%{public?: true, sortable?: false, filterable?: true}, true)
      assert V.offending?(%{public?: true, sortable?: true, filterable?: false}, true)
      refute V.offending?(%{public?: true, sortable?: false, filterable?: false}, true)
      refute V.offending?(%{public?: false, sortable?: true, filterable?: true}, true)
      refute V.offending?(%{public?: true, sortable?: true, filterable?: true}, false)
    end
  end
end
