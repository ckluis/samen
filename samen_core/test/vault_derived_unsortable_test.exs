defmodule Samen.VaultDerivedUnsortableTest do
  @moduledoc """
  A public aggregate or expression calculation derives a value from other fields, so it is a sort or filter key of its
  own. When the field it derives from is vault-routed, it declares `sortable?: false` and `filterable?: false`.

    * A reference to the resource's OWN vault-routed attribute stops the build (`Samen.Transformers.VaultDerivedUnsortable`
      raises a `Spark.Error.DslError`).
    * A reference through a relationship (a resource aggregate, `owner.dob`, an inline `first(contacts, field: :dob)`) is
      reported after the resources compile (`Samen.Verifiers.VaultDerivedUnsortable`, a warning that `--warnings-as-errors`
      makes a failed build) and fails `mix samen.verify.vault_declared_parity` (`derived_violations/1`), the same walk.

  Each case compiles a throwaway resource (`Subject`, abbrev `vdu`) with `Code.compile_string/1` and purges it. The positive
  controls compile the same shape over a field stored in clear, and over a vault-routed field with both flags declared, so a
  failure is about the field and the flags, not about the fixture. Two resources that point at each other are compiled together.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Verify.VaultDeclaredParity
  alias Samen.VaultDerived

  @subject SamenCore.Support.VaultDerivedFixture.Subject
  @both_flags "sortable? false\nfilterable? false"
  @own_pii "pii do\n vault :pii_note\n pii_attribute :note, :string, vault: :pii_note\n end"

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

  # Compile the throwaway resource, hand `fun` what the compile wrote to stderr (verifier warnings are there) while the module is
  # loaded, purge it. A `Spark.Error.DslError` of the compile propagates.
  defp with_subject(body, extra, fun) do
    purge()

    report =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        modules = Code.compile_string(source(body, extra))
        send(self(), {:compiled, Enum.any?(modules, fn {module, _binary} -> module == @subject end)})
      end)

    assert_received {:compiled, true}
    fun.(report)
  after
    purge()
  end

  defp aggregate(kind, field, opts \\ "", path \\ :patient) do
    """
    aggregates do
      #{kind} :derived_value, #{inspect(path)}#{if field, do: ", " <> inspect(field), else: ""} do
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

  # Clean: compiles, the verifier says nothing about a derived value, and the gate's walk finds nothing.
  defp assert_clean(body, extra \\ "") do
    with_subject(body, extra, fn report ->
      refute report =~ "derived_value"
      assert VaultDerived.related_violations(@subject) == []
      assert VaultDerived.own_violations(@subject) == []
      assert VaultDeclaredParity.derived_violations([@subject]) == []
    end)
  end

  # Through a relationship: the build is not stopped, the verifier reports it, and the gate's walk finds it.
  defp assert_related_refused(body, extra \\ "") do
    with_subject(body, extra, fn report ->
      assert report =~ "derived_value"
      assert report =~ "sortable? false"
      assert report =~ "filterable? false"
      assert [{_kind, :derived_value, _field}] = VaultDerived.related_violations(@subject)
      assert [message] = VaultDeclaredParity.derived_violations([@subject])
      assert message =~ "derived_value"
      # the task's verdict carries it beside the column parity violations
      assert VaultDeclaredParity.violations([@subject], ["column violation"]) == ["column violation", message]
      assert VaultDerived.own_violations(@subject) == []
    end)
  end

  # Of the resource's own attribute: the build stops.
  defp assert_own_refused(body, extra) do
    purge()
    error = assert_raise Spark.Error.DslError, fn -> ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(source(body, extra)) end) end
    message = Exception.message(error)
    assert message =~ "derived_value"
    assert message =~ "sortable? false"
    assert message =~ "filterable? false"
  after
    purge()
  end

  describe "a calculation over the resource's own vault-routed attribute stops the build" do
    test "unless it declares both flags" do
      for opts <- ["", "sortable? false", "filterable? false"] do
        assert_own_refused(calculation("note", opts), @own_pii)
      end

      assert_own_refused(calculation("label <> note", "sortable? false"), @own_pii)
    end

    test "CONTROL: both flags, a clear field and a calculation that is not public compile" do
      assert_clean(calculation("note", @both_flags), @own_pii)
      assert_clean(calculation("label"), @own_pii)
      assert_clean(String.replace(calculation("note"), "public? true", "public? false"), @own_pii)
    end
  end

  describe "an aggregate through a relationship is reported after compilation" do
    test "when its field is vault-routed on the destination and a flag is missing" do
      for opts <- ["", "sortable? false", "filterable? false"] do
        assert_related_refused(aggregate(:first, :mrn, opts))
      end
    end

    test "through a two-step relationship path" do
      assert_related_refused(aggregate(:first, :full_name, "", [:patient, :primary_provider]))
      assert_clean(aggregate(:first, :full_name, @both_flags, [:patient, :primary_provider]))
      assert_clean(aggregate(:first, :job_title, "", [:patient, :primary_provider]))
    end

    test "CONTROL: both flags, a clear field and an aggregate that is not public are clean" do
      assert_clean(aggregate(:first, :mrn, @both_flags))
      assert_clean(aggregate(:first, :job_title))
      assert_clean(String.replace(aggregate(:first, :mrn), "public? true", "public? false"))
    end

    test "an aggregate with no field (count, exists) derives from none and is skipped" do
      assert_clean(aggregate(:count, nil))
      assert_clean(aggregate(:exists, nil))
    end
  end

  describe "a calculation through a relationship is reported after compilation" do
    test "a reference through the relationship" do
      assert_related_refused(calculation("patient.mrn"))
      assert_related_refused(calculation("patient.primary_provider.full_name"))
      assert_clean(calculation("patient.mrn", @both_flags))
      assert_clean(calculation("label <> patient.job_title"))
    end

    test "an aggregate written inline in the expression, whose field: is an option and not a reference" do
      assert_related_refused(calculation("first(patient, field: :mrn)"))
      assert_related_refused(calculation("label <> first(patient, field: :mrn)", "sortable? false"))
      assert_clean(calculation("first(patient, field: :mrn)", @both_flags))
      assert_clean(calculation("first(patient, field: :job_title)"))
      assert_clean(calculation("count(patient)"))
    end

    test "a destination that is not compiled is not judged here: the compiler reports its own error for it" do
      with_subject(aggregate(:first, :mrn, "", :ghost), "", fn report ->
        refute report =~ "sortable? false"
        assert VaultDerived.related_violations(@subject) == []
        assert VaultDeclaredParity.derived_violations([@subject]) == []
      end)
    end
  end

  describe "resources whose relationships point at each other" do
    defp cycle(flags) do
      for {name, other} <- [{"A", "B"}, {"B", "A"}] do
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

          calculations do
            calculate :other_title_text, :string, expr(other.title) do
              public? true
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
      for name <- ["A", "B"] do
        module = Module.concat(SamenCore.Support.VaultDerivedFixture, "Cycle" <> name)
        :code.purge(module)
        :code.delete(module)
      end
    end

    test "compile together with an aggregate and a calculation over a field stored in clear, and nothing is reported" do
      purge_cycle()

      report =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          modules = Code.compile_string(cycle(""))
          send(self(), {:modules, modules})
        end)

      assert_received {:modules, modules}
      assert length(modules) >= 2
      refute report =~ "vault-routed"
      cycle_a = SamenCore.Support.VaultDerivedFixture.CycleA
      assert VaultDerived.related_violations(cycle_a) == []
      assert VaultDeclaredParity.derived_violations([cycle_a, SamenCore.Support.VaultDerivedFixture.CycleB]) == []
    after
      purge_cycle()
    end
  end

  describe "the detection is pure" do
    test "a vault-routed field flags and a clear field does not" do
      assert VaultDerived.offending?(%{public?: true, sortable?: true, filterable?: true}, true)
      assert VaultDerived.offending?(%{public?: true, sortable?: false, filterable?: true}, true)
      assert VaultDerived.offending?(%{public?: true, sortable?: true, filterable?: false}, true)
      refute VaultDerived.offending?(%{public?: true, sortable?: false, filterable?: false}, true)
      refute VaultDerived.offending?(%{public?: false, sortable?: true, filterable?: true}, true)
      refute VaultDerived.offending?(%{public?: true, sortable?: true, filterable?: true}, false)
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
