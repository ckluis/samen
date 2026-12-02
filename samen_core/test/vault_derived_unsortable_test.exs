defmodule Samen.VaultDerivedUnsortableTest do
  @moduledoc """
  A public aggregate or expression calculation derives a value from other fields, so it is a sort or filter key of its
  own. When the field it derives from is vault-routed, it declares `sortable?: false` and `filterable?: false`, or the
  resource does not compile: `Samen.Transformers.VaultDerivedUnsortable` raises a `Spark.Error.DslError`.

  Each case compiles a throwaway resource (`Subject`, abbrev `vdu`) with `Code.compile_string/1` and purges it. The
  positive controls compile the same shape over a field stored in clear, and over a vault-routed field with both flags
  declared, so a failure is about the field and the flags, not about the fixture. Two resources that point at each other
  are compiled together to show what happens when a destination cannot be compiled first.
  """
  use ExUnit.Case, async: false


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
    ExUnit.CaptureIO.capture_io(:stderr, fn -> send(self(), {:compiled, Code.compile_string(source(body, extra))}) end)
    assert_received {:compiled, modules}
    modules
  after
    purge()
  end

  defp assert_clean(body, extra \\ "") do
    modules = compile!(body, extra)
    assert Enum.any?(modules, fn {module, _binary} -> module == @subject end)
  end

  defp assert_refused(body, name, extra \\ "") do
    error = assert_raise Spark.Error.DslError, fn -> compile!(body, extra) end
    message = Exception.message(error)
    assert message =~ "#{name}"
    assert message =~ "sortable? false"
    assert message =~ "filterable? false"
  end

  # The destination cannot be compiled first: whether the field is vault-routed cannot be checked, so the resource is refused
  # with a message that says to declare both flags.
  defp assert_unverifiable(body, name) do
    error = assert_raise Spark.Error.DslError, fn -> compile!(body, "") end
    message = Exception.message(error)
    assert message =~ "#{name}"
    assert message =~ "cannot be compiled before"
    assert message =~ "sortable? false"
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

    test "over a destination that is not compiled is refused, and declaring both flags is the way out" do
      assert_unverifiable(aggregate(:mrn, "", :ghost), "derived_value")
      assert_clean(aggregate(:mrn, @both_flags, :ghost))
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

    test "through a destination that is not compiled is refused, and declaring both flags is the way out" do
      assert_unverifiable(calculation("ghost.mrn"), "derived_value")
      assert_clean(calculation("ghost.mrn", @both_flags))
    end

    test "over fields stored in clear compiles with no flags" do
      assert_clean(calculation("label <> patient.job_title"))
    end
  end

  describe "the detection is pure" do
    test "a vault-routed field flags and a clear field does not" do
      alias Samen.Transformers.VaultDerivedUnsortable, as: V
      assert V.offending?(%{public?: true, sortable?: true, filterable?: true}, true)
      assert V.offending?(%{public?: true, sortable?: false, filterable?: true}, true)
      assert V.offending?(%{public?: true, sortable?: true, filterable?: false}, true)
      refute V.offending?(%{public?: true, sortable?: false, filterable?: false}, true)
      refute V.offending?(%{public?: false, sortable?: true, filterable?: true}, true)
      refute V.offending?(%{public?: true, sortable?: true, filterable?: true}, false)
    end
  end

  describe "two resources whose relationships point at each other" do
    defp cycle(a_flags, b_flags) do
      for {name, other, flags} <- [{"A", "B", a_flags}, {"B", "A", b_flags}] do
        """
        defmodule SamenCore.Support.VaultDerivedFixture.Cycle#{name} do
          use Ash.Resource,
            domain: nil,
            validate_domain_inclusion?: false,
            data_layer: Ash.DataLayer.Ets,
            extensions: [SamenCore.Support.VaultDerivedExt]

          attributes do
            uuid_primary_key :id
            attribute :title, :string, public?: true
          end

          relationships do
            belongs_to :other, SamenCore.Support.VaultDerivedFixture.Cycle#{other} do
              public? true
              attribute_type :uuid
            end
          end

          aggregates do
            first :other_title, :other, :title do
              public? true
              #{flags}
            end
          end

          actions do
            defaults [:read]
          end
        end
        """
      end
      |> Enum.join("\n")
    end

    defp purge_cycle do
      for name <- ["A", "B"], module <- [Module.concat(SamenCore.Support.VaultDerivedFixture, "Cycle" <> name)] do
        :code.purge(module)
        :code.delete(module)
      end
    end

    test "compile together; an aggregate with no flags is refused naming it, because its destination cannot be checked" do
      purge_cycle()

      error =
        assert_raise Spark.Error.DslError, fn ->
          ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(cycle("", "")) end)
        end

      message = Exception.message(error)
      assert message =~ "other_title"
      assert message =~ "cannot be compiled before"
      assert message =~ "sortable? false"
    after
      purge_cycle()
    end

    test "CONTROL: the same pair compiles when both aggregates declare both flags" do
      purge_cycle()
      flags = "sortable? false\nfilterable? false"

      modules = ExUnit.CaptureIO.capture_io(:stderr, fn -> send(self(), {:modules, Code.compile_string(cycle(flags, flags))}) end)
      assert is_binary(modules)
      assert_received {:modules, compiled}
      assert length(compiled) >= 2
    after
      purge_cycle()
    end
  end

  describe "transformer ordering" do
    alias Samen.Transformers.VaultDerivedUnsortable, as: T

    test "runs after MaterializePii and after no other transformer, and before none" do
      assert T.after?(Samen.Transformers.MaterializePii)
      refute T.after?(Samen.Transformers.ApiKeyScopePolicy)
      refute T.after?(Samen.Transformers.AbbrevStorage)
      refute T.before?(Samen.Transformers.MaterializePii)
      refute T.before?(Samen.Transformers.AbbrevStorage)
    end
  end
end
