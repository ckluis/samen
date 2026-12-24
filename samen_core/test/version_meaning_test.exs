defmodule Samen.VersionMeaningTest do
  @moduledoc """
  The history table of a versioned resource describes itself: `Samen.Transformers.VersionMeaning` gives the table, its columns and
  its link to the record a text, because no author writes that resource. Each sentence is held beside the rows a write leaves.
  """
  use ExUnit.Case, async: false

  alias Ash.Resource.Info
  alias Samen.CatalogMeaning
  alias Samen.Transformers.VersionMeaning
  alias SamenCore.Support.Versioning.{Contact, Snapshot}
  alias Spark.Dsl.Transformer

  @repo SamenCore.TestRepo
  @fields [:id, :version_action_type, :changes, :version_source_id, :version_inserted_at, :version_updated_at]

  setup do
    Samen.TestSandbox.shared!(@repo)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    org = Ash.UUID.generate()
    {:ok, org: org, actor: %{id: "u:#{org}", org_id: org, role: :member, kind: :tenant, plane: :tenant}}
  end

  defp text(resource, field), do: Info.attribute(resource, field).description

  # the entity itself: a compiled resource also keeps its attributes in a cache the transformer runs before
  defp entity_text(dsl, field), do: Enum.find(Transformer.get_entities(dsl, [:attributes]), &(&1.name == field)).description

  defp create!(resource, org, actor) do
    attrs = Map.merge(%{org_id: org, label: "First"}, Samen.Factory.person("Ada", "Quill", email: "ada-#{System.unique_integer([:positive])}@example.test"))
    resource |> Ash.Changeset.for_create(:create, attrs, actor: actor) |> Ash.create!(actor: actor)
  end

  defp versions(resource, record, actor) do
    Module.concat(resource, Version)
    |> Ash.read!(actor: actor)
    |> Enum.filter(&(&1.version_source_id == record.id))
    |> Enum.sort_by(& &1.version_inserted_at, DateTime)
  end

  test "the history table, its fields and its link to the record are described in both modes" do
    for version <- [Contact.Version, Snapshot.Version] do
      texts = [Info.description(version), Info.relationship(version, :version_source).description | Enum.map(@fields, &text(version, &1))]

      for text <- texts do
        assert is_binary(text) and String.length(text) in 20..300, "#{inspect(version)}: #{inspect(text)}"
        Samen.VaultTokenAssert.refute_vault_token(text)
      end

      assert Enum.uniq(texts) == texts
    end

    # CONTROL: the resource whose history it is says nothing of the kind by itself
    refute Info.description(Contact) == Info.description(Contact.Version)
  end

  test "the catalog gate has nothing to say about a history table" do
    {tables, []} = CatalogMeaning.introspect([Contact.Version, Snapshot.Version])
    assert CatalogMeaning.check(tables, [], nil) == []

    # CONTROL: the gate names what an undescribed resource leaves open
    {tables, []} = CatalogMeaning.introspect([Contact])
    assert Enum.any?(CatalogMeaning.check(tables, [], nil), &(&1 =~ "svc_contact: undescribed"))
  end

  test "one row for each create and update, for the own organization, as the texts say", %{org: org, actor: actor} do
    record = create!(Snapshot, org, actor)
    record = record |> Ash.Changeset.for_update(:update, %{label: "Second"}, actor: actor) |> Ash.update!(actor: actor)

    assert Info.description(Snapshot.Version) =~ "one row for each create, update, archive and delete"
    assert Enum.map(versions(Snapshot, record, actor), & &1.version_action_type) == [:create, :update]

    stranger = %{actor | org_id: Ash.UUID.generate()}
    assert Info.description(Snapshot.Version) =~ "Reads are limited to the actor's own organization"
    assert versions(Snapshot, record, stranger) == []
  end

  test "changes holds the changed fields or all of them, and a vault-routed one as its reference", %{org: org, actor: actor} do
    said = text(Contact.Version, :changes)
    assert said =~ "either the changed ones or all of them"
    assert said =~ "never as clear text"

    [partial, full] =
      for resource <- [Contact, Snapshot] do
        record = create!(resource, org, actor)
        record |> Ash.Changeset.for_update(:update, %{label: "Second"}, actor: actor) |> Ash.update!(actor: actor)
        [create, update] = versions(resource, record, actor)
        refute inspect(create.changes) =~ "Quill"
        # CONTROL: a plain field is there in clear, so the absence above is the vault's doing
        assert inspect(create.changes) =~ "First"
        update.changes
      end

    assert Map.keys(partial) == ["label"]
    assert "full_name" in Map.keys(full)
  end

  test "a text the resource already has is kept, and a resource that is no history table is left alone" do
    dsl = Contact.Version.spark_dsl_config()
    own = %{Info.attribute(dsl, :changes) | description: "What the auditors call the delta."}
    dsl = Transformer.replace_entity(dsl, [:attributes], own, &(&1.name == :changes))
    dsl = Transformer.set_option(dsl, [:resource], :description, "The audit ledger of contacts.")

    assert {:ok, kept} = VersionMeaning.transform(dsl)
    assert entity_text(kept, :changes) == "What the auditors call the delta."
    assert Info.description(kept) == "The audit ledger of contacts."

    # CONTROL: an empty text is filled
    empty = Transformer.replace_entity(dsl, [:attributes], %{own | description: nil}, &(&1.name == :changes))
    assert {:ok, filled} = VersionMeaning.transform(empty)
    assert entity_text(filled, :changes) == text(Contact.Version, :changes)

    # a record's own table gets no text from here, at compile time either
    assert Info.description(Contact) == nil
    assert Info.attribute(Contact, :id).description != text(Contact.Version, :id)
    plain = Contact.spark_dsl_config()
    assert VersionMeaning.transform(plain) == {:ok, plain}
  end
end
