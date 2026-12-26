defmodule Samen.Schema.V09 do
  @moduledoc false
  # The step of the `samen` schema (ADR-055) that makes
  #
  #   * the list of stopped addresses, `dlv_stopped_address` (`Samen.Delivery.StoppedAddress`);
  #   * in a table of model calls that was made without it, the column for the tokens written to the prompt cache (`Samen.AI.ModelCall`).
  #     An app without that table has nothing to do for it: the migration that makes the table makes the column.
  #
  # An app needs the step when it has a scope that writes to people, or the framework's AI domain.
  #
  # The way back keeps a list that has entries: it says who asked for no more emails, and the release before does not mind the table.
  #
  # The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.AI.ModelCall
  alias Samen.Delivery.{DeliverabilityMigration, StoppedAddress}
  alias Samen.Schema.{Adopt, Ctx, Version}

  @list ["dlv_stopped_address"]
  @calls "ai_model_call"
  @written "sam_cache_write_input_tokens"

  @impl true
  def tables, do: @list

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["makes the list of the addresses an organization writes to no more, and the column for tokens written to the prompt cache"]}

  @impl true
  def needed?, do: StoppedAddress.used?() or Samen.AI.Domain in Samen.HostDomains.registry() or Samen.AI.Trace.store_configured?()

  @impl true
  def pending_groups(repo, component) do
    list = if needed?() and not Map.has_key?(Version.groups(repo, component), "stopped_addresses"), do: [stopped_addresses: @list], else: []
    if needed?() and column_missing?(repo), do: list ++ [cache_write_tokens: [@calls]], else: list
  end

  @impl true
  def plan(ctx, :stopped_addresses), do: Adopt.plan(ctx, @list)

  def plan(_ctx, :cache_write_tokens) do
    missing = %{table: @calls, kind: :column, name: @written, expected: :present, actual: :absent}
    {:converge, %{name: "made without the column for tokens written to the cache", fingerprint: &(&1 == [missing]), converge: fn _ctx -> [] end}, [missing], []}
  end

  @impl true
  def up(%Ctx{} = ctx) do
    {list, notes} = if Map.has_key?(ctx.groups, "stopped_addresses"), do: {:recorded, []}, else: Adopt.ensure(ctx, @list, &DeliverabilityMigration.up_stopped_address/0)
    column = if column_missing?(ctx.repo), do: ModelCall.Migration.add_cache_write(ctx.caller), else: :there
    made = for {group, origin} when origin in [:created, :adopted, :ok] <- [stopped_addresses: list, cache_write_tokens: column], into: %{}, do: {Atom.to_string(group), origin(origin)}
    if made != %{}, do: Ecto.Migration.execute(Version.record_groups_sql(ctx.component, made, release()))
    {:ok, notes}
  end

  defp origin(:adopted), do: "adopted"
  defp origin(_made), do: "created"

  defp release, do: to_string(Application.spec(:samen_core, :vsn))

  @impl true
  def down(%Ctx{} = ctx) do
    if ctx.groups["stopped_addresses"] == "created" and empty?(ctx.repo), do: DeliverabilityMigration.down_stopped_address()
    # only a column this step made; a table that is gone took it along
    if ctx.groups["cache_write_tokens"] == "created" and MapSet.member?(ctx.existing, @calls), do: ModelCall.Migration.remove_cache_write()
    Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, ["stopped_addresses", "cache_write_tokens"]))
    :ok
  end

  defp column_missing?(repo) do
    sql = "SELECT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass($1) AND attname = $2 AND NOT attisdropped)"
    repo.query!("SELECT to_regclass($1) IS NOT NULL", [@calls]).rows == [[true]] and repo.query!(sql, [@calls, @written]).rows == [[false]]
  end

  # locked until the migration ends, so what is looked at is what is dropped
  defp empty?(repo) do
    repo.query!("SET LOCAL row_security = off")
    repo.query!("LOCK TABLE dlv_stopped_address IN ACCESS EXCLUSIVE MODE")
    repo.query!("SELECT 1 FROM dlv_stopped_address LIMIT 1").num_rows == 0
  end
end
