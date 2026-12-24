defmodule Samen.Marketing.Migration do
  @moduledoc """
  What the Marketing resources gain after an app has mounted them. The tables belong to the app and carry its prefixes, so the
  names are derived from the resources; the app adds one migration that calls the function.

      defmodule MyApp.Repo.Migrations.MarketingCampaignRuns do
        use Samen.Migration

        def up, do: Samen.Marketing.Migration.add_campaign_runs(__MODULE__, MyApp.Marketing)
        def down, do: Samen.Marketing.Migration.remove_campaign_runs(MyApp.Marketing)
      end
  """

  import Ecto.Migration

  alias Samen.Marketing.Mount

  @campaign [:run, :started_at, :audience_after, :audience_read_at, :failure_reason, :template_id, :segment_id]
  @send [:run, :taken_at, :reason]

  @doc """
  Add the columns a campaign needs to be sent in the background, all empty or with a default; the index that holds one email per
  campaign and subscriber; the index of the queued emails; and the catalog rows. `caller` is the migration, `domain` the module that
  says `use Samen.Scopes.Marketing`.

  It raises, and changes nothing, when the stored emails already repeat a campaign and subscriber: which of them stays is a
  person's decision (`repeated/2`).
  """
  @spec add_campaign_runs(module(), module()) :: :ok
  def add_campaign_runs(caller, domain) do
    {:ok, %{campaign: campaign, send: send} = mount} = Mount.fetch(domain)
    {campaigns, sends} = {table_of(campaign), table_of(send)}
    refuse_repeated!(mount)

    alter table(campaigns) do
      add(column(campaign, :run), :integer, null: false, default: 0)
      add(column(campaign, :started_at), :utc_datetime)
      add(column(campaign, :audience_after), :uuid)
      add(column(campaign, :audience_read_at), :utc_datetime)
      add(column(campaign, :failure_reason), :text)
      add(column(campaign, :template_id), reference(campaign, :template_id, mount.template))
      add(column(campaign, :segment_id), reference(campaign, :segment_id, mount.segment))
    end

    alter table(sends) do
      add(column(send, :run), :integer)
      add(column(send, :taken_at), :utc_datetime)
      add(column(send, :reason), :text)
    end

    create(unique_index(sends, [column(send, :campaign_id), column(send, :subscriber_id)], name: "#{sends}_campaign_recipient_index"))

    create(
      index(sends, [column(send, :campaign_id), column(send, :id)], name: "#{sends}_queued_index", where: "#{column(send, :status)} = 'queued'")
    )

    Samen.Migration.__catalog_sync__(caller, [campaign], only: @campaign)
    Samen.Migration.__catalog_sync__(caller, [send], only: @send)
    :ok
  end

  @doc "Remove what `add_campaign_runs/2` added."
  @spec remove_campaign_runs(module()) :: :ok
  def remove_campaign_runs(domain) do
    {:ok, %{campaign: campaign, send: send}} = Mount.fetch(domain)
    sends = table_of(send)
    Samen.Migration.__catalog_sync_down__([send], only: @send)
    Samen.Migration.__catalog_sync_down__([campaign], only: @campaign)
    drop(index(sends, [column(send, :campaign_id), column(send, :id)], name: "#{sends}_queued_index"))
    drop(unique_index(sends, [column(send, :campaign_id), column(send, :subscriber_id)], name: "#{sends}_campaign_recipient_index"))
    for {resource, names} <- [{send, @send}, {campaign, @campaign}], do: alter(table(table_of(resource)), do: for(n <- names, do: remove(column(resource, n))))
    :ok
  end

  @doc "How many pairs of campaign and subscriber have more than one stored email. `add_campaign_runs/2` needs 0."
  @spec repeated(module(), Ecto.Repo.t()) :: non_neg_integer()
  def repeated(domain, repo) do
    {:ok, %{send: send}} = Mount.fetch(domain)
    {campaign, subscriber} = {column(send, :campaign_id), column(send, :subscriber_id)}

    %{rows: [[count]]} =
      repo.query!(
        "SELECT count(*) FROM (SELECT 1 FROM #{table_of(send)} WHERE #{campaign} IS NOT NULL GROUP BY #{campaign}, #{subscriber} HAVING count(*) > 1) r"
      )

    count
  end

  defp refuse_repeated!(%{domain: domain, send: send}) do
    case repeated(domain, repo()) do
      0 ->
        :ok

      count ->
        raise "#{table_of(send)} holds #{count} pair(s) of campaign and subscriber with more than one email. " <>
                "Decide which row of each stays (step D46 of the upgrade guide), then migrate again. Nothing was changed."
    end
  end

  defp reference(resource, name, target) do
    references(table_of(target), column: column(target, :id), type: :uuid, name: "#{table_of(resource)}_#{column(resource, name)}_fkey")
  end

  defp table_of(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp column(resource, name), do: Ash.Resource.Info.attribute(resource, name).source
end
