defmodule Samen.WebTest.Repo.Migrations.TicketListIndex do
  @moduledoc "The index of the ticket list, newest first, on the two ticket tables this test host made itself: it lists no suite, so step 16 leaves them alone."
  use Samen.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {"wsk_ticket", ["wsk_org_id", "wsk_inserted_at", "wsk_id"], "wsk_ticket_org_inserted_at_id_idx"},
    {"wqk_ticket", ["wqk_org_id", "wqk_inserted_at", "wqk_id"], "wqk_ticket_org_inserted_at_id_idx"}
  ]

  def up, do: create_org_keyset_indexes(@indexes, concurrently: true)
  def down, do: drop_org_keyset_indexes(@indexes, concurrently: true)
end
