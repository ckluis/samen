defmodule Samen.Schema.V09 do
  @moduledoc false
  # The step of the `samen` schema (ADR-055) that makes the list of stopped addresses, `dlv_stopped_address`
  # (`Samen.Delivery.StoppedAddress`). An app needs the step when it has a scope that writes to people, a mount of its own or the framework's.
  #
  # The way back keeps a list that has entries: it says who asked for no more emails, and the release before does not mind the table.
  #
  # The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Delivery.{DeliverabilityMigration, StoppedAddress}
  alias Samen.Schema.{Adopt, Ctx, Version}

  @groups [stopped_addresses: ["dlv_stopped_address"]]

  @impl true
  def tables, do: Enum.flat_map(@groups, &elem(&1, 1))

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["makes the list of the addresses an organization writes to no more"]}

  @impl true
  def needed?, do: StoppedAddress.used?()

  @impl true
  def up(%Ctx{} = ctx) do
    [stopped_addresses: tables] = @groups
    {origin, notes} = Adopt.ensure(ctx, tables, &DeliverabilityMigration.up_stopped_address/0)
    Ecto.Migration.execute(Version.record_groups_sql(ctx.component, %{"stopped_addresses" => Atom.to_string(origin)}, release()))
    {:ok, notes}
  end

  defp release, do: to_string(Application.spec(:samen_core, :vsn))

  @impl true
  def down(%Ctx{} = ctx) do
    if ctx.groups["stopped_addresses"] == "created" and empty?(ctx.repo), do: DeliverabilityMigration.down_stopped_address()
    Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, Enum.map(@groups, fn {group, _tables} -> Atom.to_string(group) end)))
    :ok
  end

  # locked until the migration ends, so what is looked at is what is dropped
  defp empty?(repo) do
    repo.query!("SET LOCAL row_security = off")
    repo.query!("LOCK TABLE dlv_stopped_address IN ACCESS EXCLUSIVE MODE")
    repo.query!("SELECT 1 FROM dlv_stopped_address LIMIT 1").num_rows == 0
  end
end
