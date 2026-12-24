defmodule Samen.Marketing.MigrationTest do
  @moduledoc """
  The migration that prepares an app's Marketing tables for sending in the background (ADR-014 §7): it holds one email per campaign
  and subscriber, it changes nothing when the stored emails already repeat one, and it can be undone.
  """
  use ExUnit.Case, async: false

  alias Samen.Marketing.Migration
  alias Samen.SchemaScratch, as: Scratch
  alias SamenCore.Support.SuppressionFixture

  defmodule Runs do
    use Samen.Migration
    def up, do: Migration.add_campaign_runs(__MODULE__, SuppressionFixture)
    def down, do: Migration.remove_campaign_runs(SuppressionFixture)
  end

  @version 20_300_901_000_000

  setup_all do
    Scratch.start_all!("campaign")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    Scratch.migrate_host!()
    # the host's first migration lists the fields the resources have today; an app that mounted them before has only its columns
    query!("DELETE FROM fld_field WHERE fld_table_name IN ('sxc_campaign', 'sxn_send') AND fld_column_name NOT IN (SELECT column_name FROM information_schema.columns)")
    %{org: Ecto.UUID.generate()}
  end

  defp run(direction \\ :up), do: Scratch.migrate(Scratch.Repo, [{@version, Runs}], direction)
  defp query!(sql, args \\ []), do: Scratch.Repo.query!(sql, args).rows
  defp columns, do: query!("SELECT table_name, column_name FROM information_schema.columns WHERE table_name IN ('sxc_campaign', 'sxn_send') ORDER BY 1, 2")
  defp fields, do: query!("SELECT fld_column_name FROM fld_field WHERE fld_table_name IN ('sxc_campaign', 'sxn_send') ORDER BY 1") |> List.flatten()
  defp indexes, do: query!("SELECT indexname FROM pg_indexes WHERE tablename = 'sxn_send' ORDER BY 1") |> List.flatten()

  # The app's own rows: raw, as an older release stored them.
  defp insert!(table, prefix, org, more) do
    id = Ecto.UUID.generate()
    row = Map.merge(%{"id" => id, "org_id" => org}, more)
    names = Enum.map_join(Map.keys(row), ", ", &"#{prefix}_#{&1}")
    values = Enum.map_join(Map.values(row), ", ", &"'#{&1}'")
    query!("INSERT INTO #{table} (#{names}, #{prefix}_inserted_at, #{prefix}_updated_at) VALUES (#{values}, now(), now())")
    id
  end

  defp email!(org, campaign, subscriber) do
    refs = if campaign, do: %{"campaign_id" => campaign}, else: %{}
    insert!("sxn_send", "sxn", org, Map.merge(refs, %{"subscriber_id" => subscriber, "status" => "queued"}))
  end

  # The statement of the guide that starts with `start`, up to its semicolon.
  defp statement(start) do
    guide = File.read!(Path.expand("../../../docs/upgrade/from-v0.1.0.md", __DIR__))
    [_, rest] = String.split(guide, start, parts: 2)
    query!(String.replace(start <> hd(String.split(rest, ";", parts: 2)), "xxx_", "sxn_"))
  end

  test "stored repeats are named by their number and nothing is changed; without them it holds one email per person", %{org: org} do
    campaign = insert!("sxc_campaign", "sxc", org, %{"name" => "Spring", "status" => "draft"})
    [one, two] = for _ <- 1..2, do: insert!("sxs_subscriber", "sxs", org, %{"status" => "active"})
    keep = email!(org, campaign, one)
    # rows of the same second are told apart by their id; these two are not of the same second
    query!("UPDATE sxn_send SET sxn_inserted_at = now() - interval '1 day' WHERE sxn_id = '#{keep}'")
    twin = email!(org, campaign, one)
    email!(org, campaign, two)
    # without a campaign a person can have any number of emails
    for _ <- 1..3, do: email!(org, nil, one)

    {before, listed} = {columns(), fields()}
    assert Migration.repeated(SuppressionFixture, Scratch.Repo) == 1
    assert_raise RuntimeError, ~r/sxn_send holds 1 pair\(s\) of campaign and subscriber with more than one email/, fn -> run() end
    assert {columns(), fields()} == {before, listed}

    # the two statements of step D46 of the upgrade guide, with this app's names
    assert statement("SELECT count(*) FROM (SELECT 1 FROM xxx_send") == [[1]]
    statement("UPDATE xxx_send SET")
    assert query!("SELECT sxn_id::text FROM sxn_send WHERE sxn_campaign_id IS NULL AND sxn_id IN ('#{keep}', '#{twin}')") == [[twin]]
    assert Migration.repeated(SuppressionFixture, Scratch.Repo) == 0
    run()

    added = Enum.map(columns() -- before, &List.last/1)

    assert added ==
             ~w(sxc_audience_after sxc_audience_read_at sxc_failure_reason sxc_run sxc_segment_id sxc_started_at sxc_template_id sxn_reason sxn_run sxn_taken_at)

    assert Enum.sort(fields() -- listed) == added
    assert query!("SELECT sxc_run, sxc_failure_reason FROM sxc_campaign") == [[0, nil]]
    assert "sxn_send_queued_index" in indexes()

    assert_raise Postgrex.Error, ~r/sxn_send_campaign_recipient_index/, fn -> email!(org, campaign, one) end
    email!(org, nil, one)
    assert query!("SELECT count(*) FROM sxn_send WHERE sxn_id = '#{keep}'") == [[1]]
  end

  test "it can be undone" do
    before = {columns(), fields(), indexes()}
    run()
    assert {columns(), fields(), indexes()} != before
    run(:down)
    assert {columns(), fields(), indexes()} == before
  end
end
