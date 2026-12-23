defmodule Samen.DsarMoveVaultTest do
  @moduledoc """
  Upgrade step D26, run from the guide's own text: a field moves from the secret-class vault to a personal-data vault by a
  change of the resource and one `UPDATE`. Two resources stand for the two sides of the deploy: `Document` still declares
  `:pii_secret`; `Activity` declares a personal-data vault while its row, as after the deploy and before the statement, is
  stored under `pii_secret`. Nothing else in the vault or in the app's tables changes, and an erasure reaches the moved row.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  alias Core.Ctx.Activity
  alias Samen.Dsar
  alias SamenCore.Support.ApprovalsFixture.Document
  alias SamenCore.TestRepo, as: Repo

  @guide Path.expand("../../docs/upgrade/from-v0.1.0.md", __DIR__)
  @plain "ACME-CONTRACT-TERMS"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Samen.Kms.FileBacked.simulate_outage(false)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    %{org: Ecto.UUID.generate()}
  end

  # the statement as printed, with the names the step tells the reader to fill in
  defp guide_update(table, id, names \\ %{}) do
    [_, step] = String.split(File.read!(@guide), "### D26. ", parts: 2)
    [step | _] = String.split(step, "\n### ", parts: 2)
    [_, sql] = Regex.run(~r/```sql\n(.*?)```/s, step)

    %{"abc_widget" => table, "abc_id" => id}
    |> Map.merge(names)
    |> Enum.reduce(sql, fn {from, to}, sql -> String.replace(sql, from, to) end)
    |> String.trim()
    |> String.trim_trailing(";")
  end

  defp move_document!, do: Repo.query!(guide_update("apd_document", "apd_id"))

  defp document(org) do
    Document |> Ash.Changeset.for_create(:create, %{org_id: org, title: "t", secret: @plain}) |> Ash.create!(authorize?: false)
  end

  defp read(resource, id, field, plane) do
    resource
    |> Ash.get!(id, authorize?: false)
    |> Ash.load!([field], authorize?: false)
    |> resolve_on_plane(resource, plane, repo: Repo)
    |> Map.fetch!(field)
  end

  defp rows(table, order), do: Repo.query!("SELECT to_jsonb(t) FROM #{table} t ORDER BY #{order}").rows |> List.flatten()

  defp export!(id, org) do
    assert {:ok, bundle} = Dsar.export_subject(id, repo: Repo, plane: :tenant, org_id: org, domains: [SamenCore.Support.ApprovalsFixture])
    bundle
  end

  test "an app that has not moved the field reads it in clear and its export names it; after the statement the export has the value", %{org: org} do
    doc = document(org)

    assert_plane_clear!(read(Document, doc.id, :secret, :tenant), @plain)
    assert %{personal_data: [], withheld: [%{field: "secret", current: true}]} = export!(doc.id, org)

    assert %{num_rows: 1} = move_document!()

    bundle = export!(doc.id, org)
    assert [%{vault: "pii_sensitive", label: "pii_sensitive/secret", value: @plain, current: true}] = bundle.personal_data
    assert bundle.withheld == []
    # the statement without the deploy: masked, not an error
    assert_plane_masked!(read(Document, doc.id, :secret, :tenant), @plain)
  end

  test "after the deploy the field reads masked until the statement has run, then in clear for the tenant only", %{org: org} do
    activity = Activity |> Ash.Changeset.for_create(:create, %{org_id: org, attendee_note: @plain}) |> Ash.create!(authorize?: false)
    assert_plane_clear!(read(Activity, activity.id, :attendee_note, :tenant), @plain)

    # the row as the previous release stored it
    Repo.query!("UPDATE pii_vault SET vault_name = 'pii_secret', label = 'pii_secret/attendee_note' WHERE subject_id = $1", [activity.id])
    assert_plane_masked!(read(Activity, activity.id, :attendee_note, :tenant), @plain)

    names = %{"pii_sensitive" => "pii_note", "'secret'" => "'attendee_note'", "/secret" => "/attendee_note"}
    table = AshPostgres.DataLayer.Info.table(Activity)
    id = to_string(Ash.Resource.Info.attribute(Activity, :id).source)
    assert %{num_rows: 1} = Repo.query!(guide_update(table, id, names))

    assert_plane_clear!(read(Activity, activity.id, :attendee_note, :tenant), @plain)
    assert_plane_masked!(read(Activity, activity.id, :attendee_note, :operator), @plain)
  end

  test "the statement changes only the vault name and label of the field's own rows: tokens, keys, other secrets and the app's tables stay",
       %{org: org} do
    doc = document(org)
    # another table's field of the same name, and a sign-in secret of a credential
    {:ok, _} = Samen.Vault.store_field(Ecto.UUID.generate(), :pii_secret, :secret, "another table's", Repo)
    {:ok, _} = Samen.Vault.store_field(Ecto.UUID.generate(), :pii_secret, :totp_secret, "seed", Repo)
    {vault, table} = {rows("pii_vault", "token"), rows("apd_document", "apd_id")}

    assert %{num_rows: 1} = move_document!()

    # blind indexes are columns of the app's own tables, which the statement does not name
    assert rows("apd_document", "apd_id") == table

    assert rows("pii_vault", "token") ==
             Enum.map(vault, fn row ->
               if row["subject_id"] == doc.id,
                 do: Map.merge(row, %{"vault_name" => "pii_sensitive", "label" => "pii_sensitive/secret"}),
                 else: row
             end)

    # run twice, it finds nothing more to do
    assert %{num_rows: 0} = move_document!()
  end

  test "an erasure reaches a moved row and a row that was not moved alike", %{org: org} do
    moved = document(org)
    move_document!()
    kept = document(org)
    assert inspect(export!(moved.id, org)) =~ @plain

    for {doc, vault} <- [{moved, "pii_sensitive"}, {kept, "pii_secret"}] do
      assert {:ok, %{report: %{outcome: "shredded", vault_rows_sealed: 1}}} = Samen.Erasure.shred(doc.id, repo: Repo, org_id: org)

      bundle = export!(doc.id, org)
      assert [%{state: "shredded", vault: ^vault}] = bundle.personal_data ++ bundle.withheld
      refute inspect(bundle) =~ @plain
      assert {:error, :shredded} = Samen.Kms.adapter().unwrap(doc.id)
    end
  end
end
