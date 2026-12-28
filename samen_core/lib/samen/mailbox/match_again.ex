defmodule Samen.Mailbox.MatchAgain do
  @moduledoc false
  # `Samen.Mailbox.match_again/1`: the stored emails that are on no record, a page at a time, matched as `Samen.Mailbox.Sync` matches a new one.
  # Only the address of the other side is decrypted. An email that is on a record is not touched, and one that finds none stays as it is.

  import Ash.Expr, only: [expr: 1]
  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Mailbox.{Config, Match, Sync}
  alias Samen.Suite.Names

  @type counts :: %{put_on_a_record: non_neg_integer(), still_on_none: non_neg_integer(), not_ready: non_neg_integer()}

  @page 200

  @spec run(keyword()) :: counts()
  def run(opts) do
    # text: the names of a suite and its resource
    message = Keyword.get_lazy(opts, :message, fn -> suite("Mailbox", "MailMessage") end)
    person = Keyword.get_lazy(opts, :person, fn -> suite("Crm", "Person") end)
    company = Keyword.get_lazy(opts, :company, fn -> suite("Crm", "Company") end)
    repo = AshPostgres.DataLayer.Info.repo(message, :mutate)

    config = fn org_id ->
      %Config{org_id: org_id, repo: repo, provider: nil, connection_resource: nil, message_resource: message, person_resource: person, company_resource: company}
    end

    pages(config, message, Keyword.get(opts, :page, @page), nil, %{put_on_a_record: 0, still_on_none: 0, not_ready: 0})
  end

  defp suite(scope, name) do
    case Names.resolve_key(scope, name) do
      {:ok, module} -> module
      # text: for who runs the command on the server
      _ -> raise ArgumentError, "no #{scope}.#{name} in this app: name the app's own resources, `match_again(message: …, person: …, company: …)`"
    end
  end

  defp pages(config, message, page, after_id, counts) do
    rows =
      message
      |> Ash.Query.filter(is_nil(subject_id))
      |> later(after_id)
      |> Ash.Query.select([:id, :org_id, :counterparty_address])
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(page)
      # authz-scope: the framework's own work; every organization, and each email is matched within its own
      |> Ash.read!(authorize?: false)

    counts = rows |> Enum.group_by(& &1.org_id) |> Enum.reduce(counts, fn {org_id, of_org}, acc -> look_at(config.(org_id), of_org, acc) end)
    if length(rows) == page, do: pages(config, message, page, List.last(rows).id, counts), else: counts
  end

  defp later(query, nil), do: query
  defp later(query, id), do: Ash.Query.filter(query, id > ^id)

  defp look_at(config, rows, counts) do
    if Match.ready?(config) do
      rows
      |> PiiResolution.resolve(config.message_resource, %{plane: :tenant}, repo: config.repo)
      |> Enum.reduce(counts, fn row, acc -> count(acc, put(row, config)) end)
    else
      %{counts | not_ready: counts.not_ready + length(rows)}
    end
  end

  # somebody put it on a record, or deleted it, while its page was read
  defp count(counts, :not_ours), do: counts
  defp count(counts, answer), do: Map.update!(counts, answer, &(&1 + 1))

  defp put(%{counterparty_address: address} = row, config) when is_binary(address) do
    person = Match.person_for_address(address, config)
    company = Match.company_for(person, address, config)

    case Sync.anchor(person, company) do
      {nil, nil} ->
        :still_on_none

      {key, id} ->
        row
        |> Ash.Changeset.for_update(:update, %{subject_key: key, subject_id: id, company_id: company && company.id}, authorize?: false)
        # the page was read a while ago: only while the email is still on no record
        |> Ash.Changeset.filter(expr(is_nil(subject_id)))
        |> Ash.update(authorize?: false)
        |> case do
          {:ok, _row} -> :put_on_a_record
          {:error, error} -> if stale?(error), do: :not_ours, else: raise(error)
        end
    end
  end

  # an erased address, or one that cannot be read now
  defp put(_row, _config), do: :still_on_none

  defp stale?(%{errors: errors}), do: Enum.any?(errors, &is_struct(&1, Ash.Error.Changes.StaleRecord))
end
