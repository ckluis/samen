defmodule Samen.Schema.V13 do
  @moduledoc false
  # The step of the `samen` schema that makes `pii_lookup`, the fingerprints a record is found by without decrypting any
  # (`Samen.Pii.Lookup`). An app needs it when a resource of its domains says `lookup`: the CRM's Person and Billing's Customer do.
  #
  # The table starts empty. The rows of records that are there already come from `Samen.Pii.Lookup.backfill/0`, which a person runs once.
  # The way back drops the table with its rows: each can be made again from the vault.
  #
  # The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Pii.Lookup
  alias Samen.Schema.{Adopt, Ctx, Version}

  @tables ["pii_lookup"]
  @group "lookup_fingerprints"

  @impl true
  def tables, do: @tables

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["makes the table of the fingerprints a contact and a billing customer are found by; the way back drops it"]}

  @impl true
  def needed?, do: Lookup.used?()

  @impl true
  def pending_groups(repo, component), do: if(needed?() and not Map.has_key?(Version.groups(repo, component), @group), do: [lookup_fingerprints: @tables], else: [])

  @impl true
  def plan(ctx, :lookup_fingerprints), do: Adopt.plan(ctx, @tables)

  @impl true
  def up(%Ctx{groups: %{@group => _origin}}), do: :ok

  def up(%Ctx{} = ctx) do
    {origin, notes} = Adopt.ensure(ctx, @tables, &create/0)
    Ecto.Migration.execute(Version.record_groups_sql(ctx.component, %{@group => Atom.to_string(origin)}, to_string(Application.spec(:samen_core, :vsn))))
    {:ok, notes}
  end

  @impl true
  def down(%Ctx{} = ctx) do
    if ctx.groups[@group] == "created", do: Ecto.Migration.execute("DROP TABLE pii_lookup")
    Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, [@group]))
    :ok
  end

  defp create do
    Ecto.Migration.execute("""
    CREATE TABLE pii_lookup (
      subject_id    UUID        NOT NULL,
      field         TEXT        NOT NULL,
      org_id        UUID        NOT NULL,
      fingerprints  TEXT[],
      updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (subject_id, field)
    )
    """)

    Ecto.Migration.execute("CREATE INDEX pii_lookup_fingerprints_index ON pii_lookup USING gin (fingerprints)")
    # the addresses more than one record of an organization holds
    Ecto.Migration.execute("CREATE INDEX pii_lookup_org_index ON pii_lookup (org_id, field) WHERE fingerprints IS NOT NULL")
  end
end
