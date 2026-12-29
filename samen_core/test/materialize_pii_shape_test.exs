defmodule Samen.MaterializePiiShapeTest do
  @moduledoc """
  The column `Samen.Transformers.MaterializePii` builds for a `pii_attribute`: a vault-token column that is nullable,
  public, writable, sensitive, neither sortable nor filterable (lists sort and filter by fields stored in clear), named
  with the `pii_<abbrev>_` prefix when the declared type is scalar and by AbbrevStorage when it is composite. A
  resource with no `pii_attribute` gets no vault change; one with them gets the write guard first, then the vault change.

  The compile cases build a throwaway resource (`Subject`, abbrev `vdu`) with `Code.compile_string/1` and purge it.
  """
  use ExUnit.Case, async: false

  alias SamenCore.Support.Clinical.Patient
  alias Samen.Transformers.MaterializePii
  alias Spark.Dsl.Transformer

  @subject SamenCore.Support.VaultDerivedFixture.Subject

  defp subject(pii_block) do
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

      actions do
        defaults [:read, :destroy, create: :*, update: :*]
      end

      #{pii_block}
    end
    """
  end

  defp purge do
    for module <- [@subject, Module.concat(Inspect, @subject)] do
      :code.purge(module)
      :code.delete(module)
    end
  end

  defp with_subject(pii_block, fun) do
    purge()
    ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(subject(pii_block)) end)
    fun.(@subject)
  after
    purge()
  end

  describe "the column built for a pii_attribute" do
    test "is a nullable, public, writable, sensitive vault-token column that is neither sortable nor filterable" do
      for name <- [:dob, :mrn, :full_name, :emails] do
        attribute = Ash.Resource.Info.attribute(Patient, name)
        assert attribute.type == Samen.Type.VaultField
        assert attribute.allow_nil? == true
        assert attribute.public? == true
        assert attribute.writable? == true
        assert attribute.sensitive? == true
        assert attribute.sortable? == false
        assert attribute.filterable? == false
        assert attribute.constraints == []
      end
    end

    test "a vaulted field of the operator's own is public when that field is declared `api: true`, whatever its neighbour says" do
      declared = Application.fetch_env!(:samen_core, :operator_fields)
      on_exit(fn -> Application.put_env(:samen_core, :operator_fields, declared) end)
      declare = &Application.put_env(:samen_core, :operator_fields, %{inspect(@subject) => &1})

      declare.(tax: [type: :text, vault: :pii_tax, written_by: :tenant], note: [type: :text, vault: :pii_note, written_by: :tenant])
      [tax, note] = with_subject("", &Samen.Info.operator_fields/1)
      declare.([])

      # this project has no JSON:API library, so the transformers are given the state a resource with it has
      state =
        ""
        |> with_subject(& &1.spark_dsl_config())
        |> Transformer.persist(:spark_extensions, [AshJsonApi.Resource])
        |> Transformer.set_option([:samen], :operator_fields, [%{tax | api: true}, note])

      assert {:ok, state} = Samen.Transformers.OperatorFields.transform(state)
      assert {:ok, state} = MaterializePii.transform(state)
      public = for %{type: Samen.Type.VaultField} = a <- Transformer.get_entities(state, [:attributes]), into: %{}, do: {a.name, a.public?}
      assert public == %{x_tax: true, x_note: false}
    end

    test "a scalar type takes the pii_<abbrev>_ prefix and a composite type is prefixed by its vault name" do
      assert Ash.Resource.Info.attribute(Patient, :dob).source == :pii_pat_dob
      assert Ash.Resource.Info.attribute(Patient, :mrn).source == :pii_pat_mrn
      assert Ash.Resource.Info.attribute(Patient, :full_name).source == :pat_full_name
      assert Ash.Resource.Info.attribute(Patient, :emails).source == :pat_emails
    end

    test "a scalar prefix is kept for an array and an unknown type; a map, whose storage is composite, is prefixed by its vault" do
      block = """
      pii do
        vault :pii_tags
        vault :pii_blob
        vault :pii_odd
        pii_attribute :tags, {:array, :string}, vault: :pii_tags
        pii_attribute :blob, :map, vault: :pii_blob
        pii_attribute :odd, :not_a_known_type, vault: :pii_odd
      end
      """

      with_subject(block, fn subject ->
        assert Ash.Resource.Info.attribute(subject, :tags).source == :pii_vdu_tags
        assert Ash.Resource.Info.attribute(subject, :blob).source == :vdu_blob
        assert Ash.Resource.Info.attribute(subject, :odd).source == :pii_vdu_odd
      end)
    end
  end

  defmodule ClearedCompositeType do
    @moduledoc false
    use Ash.Type

    def samen_pii_class, do: :non_pii
    @impl true
    def storage_type(_constraints), do: :map
    @impl true
    def cast_input(value, _constraints), do: {:ok, value}
    @impl true
    def cast_stored(value, _constraints), do: {:ok, value}
    @impl true
    def dump_to_native(value, _constraints), do: {:ok, value}
  end

  describe "a cleared non-PII type" do
    setup do
      prior = Application.get_env(:samen_core, :non_pii_type_clearances)

      Application.put_env(:samen_core, :non_pii_type_clearances, [
        %{type: ClearedCompositeType, cleared_by: "alice", reviewed_by: "bob", reason: "an opaque token map, never personal data"}
      ])

      on_exit(fn ->
        if prior,
          do: Application.put_env(:samen_core, :non_pii_type_clearances, prior),
          else: Application.delete_env(:samen_core, :non_pii_type_clearances)
      end)
    end

    test "with composite storage takes the scalar prefix: only a PII type with composite storage is prefixed by its vault" do
      assert Samen.Pii.Classification.classify(ClearedCompositeType) == :non_pii
      block = "pii do\n vault :pii_tok\n pii_attribute :tok, #{inspect(ClearedCompositeType)}, vault: :pii_tok\n end"

      with_subject(block, fn subject ->
        assert Ash.Resource.Info.attribute(subject, :tok).source == :pii_vdu_tok
      end)
    end
  end

  describe "the vault change" do
    test "a resource with no pii_attribute carries neither the write guard nor the vault change" do
      with_subject("", fn subject ->
        changes = subject |> Ash.Resource.Info.changes() |> Enum.map(&elem(&1.change, 0))
        refute Samen.Pii.WriteGuard in changes
        refute Samen.Vault.Change in changes
      end)
    end

    test "a resource with pii_attributes carries the write guard and the vault change" do
      block = "pii do\n vault :pii_note\n pii_attribute :note, :string, vault: :pii_note\n end"

      with_subject(block, fn subject ->
        changes = subject |> Ash.Resource.Info.changes() |> Enum.map(&elem(&1.change, 0))
        guard = Enum.find_index(changes, &(&1 == Samen.Pii.WriteGuard))
        change = Enum.find_index(changes, &(&1 == Samen.Vault.Change))
        assert is_integer(guard) and is_integer(change)
      end)
    end

    test "only a resource with a lookup takes its fingerprints along when a record is deleted for good" do
      pii = "pii do\n vault :pii_note\n pii_attribute :note, :string, vault: :pii_note\n"
      forgets = fn subject -> for %{change: {Samen.Pii.Lookup.Forget, _}, on: on} <- Ash.Resource.Info.changes(subject), do: on end

      with_subject(pii <> " lookup :note, by: :address\n end", fn subject -> assert forgets.(subject) == [[:destroy]] end)
      with_subject(pii <> " end", fn subject -> assert forgets.(subject) == [] end)
    end
  end

  describe "transformer ordering" do
    test "runs before AbbrevStorage and before nothing else" do
      assert MaterializePii.before?(Samen.Transformers.AbbrevStorage)
      refute MaterializePii.before?(Samen.Transformers.CoreAttributes)
      refute MaterializePii.after?(Samen.Transformers.AbbrevStorage)
    end
  end
end
