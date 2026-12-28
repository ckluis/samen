defmodule Samen.Schema.EarlierEngines do
  @moduledoc false
  # Release 0.9.0 is the last one that runs a workflow by its list of actions and sends the emails of a sequence itself (ADR-062). This module
  # says what of that work a database still holds, and which columns only that release reads.
  #
  # `Samen.Schema.V11` asks it for the suites an app lists, and `Samen.Automation.Migration.finish_steps/2` and
  # `Samen.Sequences.Migration.finish_sequences/2` for the tables an app mounts itself. Both refuse while there is work: nothing in this release
  # would do it.
  #
  # Tables and columns are named by the abbrevs in `prefixes`, `%{workflow: "awf", run: "aru"}`.

  alias Samen.Automation.Definition

  @type prefixes :: %{atom() => String.t()}

  # ids in a sentence; the count says how many there are
  @named 20
  @batch 500
  @unfinished ~w(available scheduled executing retryable suspended)

  @removed [workflow: ["actions", "steps_from_digest"], run: ["parked_state"]]

  @doc "The columns only 0.9.0 reads, as `{table, column}`."
  @spec columns(prefixes()) :: [{String.t(), String.t()}]
  def columns(prefixes), do: for({role, names} <- @removed, name <- names, do: {table(prefixes, role), "#{prefixes[role]}_#{name}"})

  @doc "The statements that remove `columns/1` and their catalog rows. A column that is not there is passed over."
  @spec drop_sql(prefixes()) :: [String.t()]
  def drop_sql(prefixes) do
    for {table, column} <- columns(prefixes),
        sql <- ["ALTER TABLE #{table} DROP COLUMN IF EXISTS #{column}", "DELETE FROM fld_field WHERE fld_table_name = '#{table}' AND fld_column_name = '#{column}'"],
        do: sql
  end

  @doc "What of `columns/1` the database has."
  @spec present(module(), prefixes()) :: [{String.t(), String.t()}]
  def present(repo, prefixes) do
    wanted = columns(prefixes)
    tables = wanted |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    %{rows: rows} = repo.query!("SELECT table_name::text, column_name::text FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = ANY($1)", [tables])
    found = MapSet.new(rows, &List.to_tuple/1)
    Enum.filter(wanted, &MapSet.member?(found, &1))
  end

  @doc """
  The work of a kind (`:automation` or `:outreach`) that is still open, as sentences that say what to do with 0.9.0; `[]` when there is none.
  They hold ids and counts, never a name or a text.
  """
  @spec work(module(), :automation | :outreach, prefixes()) :: [String.t()]
  def work(repo, :automation, prefixes), do: workflows(repo, prefixes) ++ parked(repo, prefixes) ++ jobs(repo, "Samen.Automation.RunWorker")
  def work(repo, :outreach, prefixes), do: enrollments(repo, prefixes) ++ sequences(repo, prefixes) ++ jobs(repo, "Samen.Sequences.SendWorker")

  # A workflow is converted when it has steps, and its list of actions is the one they were written beside.
  defp workflows(repo, prefixes) do
    if length(present(repo, Map.take(prefixes, [:workflow]))) == 2 do
      repo |> not_converted(prefixes[:workflow], nil, []) |> sentence("workflow(s) are not converted to steps", "run `mix samen.automation.convert --apply`; it names each one it cannot convert and why, so change or delete those")
    else
      []
    end
  end

  defp not_converted(repo, p, last, found) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT #{p}_id::text, #{p}_steps IS NULL, #{p}_steps_from_digest, #{p}_actions, #{p}_conditions, #{p}_resource_key
        FROM #{p}_workflow WHERE $1::text IS NULL OR #{p}_id > $1::text::uuid ORDER BY #{p}_id LIMIT #{@batch}
        """,
        [last]
      )

    found = found ++ for([id, no_steps?, digest | flat] <- rows, no_steps? or digest != flat_digest(flat), do: id)
    if length(rows) < @batch, do: found, else: not_converted(repo, p, rows |> List.last() |> hd(), found)
  end

  defp flat_digest([actions, conditions, resource_key]), do: Definition.digest(%{"actions" => actions || [], "conditions" => conditions || [], "resource_key" => resource_key})

  defp parked(repo, %{run: p} = prefixes) do
    if {table(prefixes, :run), "#{p}_parked_state"} in present(repo, prefixes) do
      repo |> ids("SELECT #{p}_id::text FROM #{p}_run WHERE #{p}_parked_state IS NOT NULL ORDER BY 1") |> sentence("run(s) are parked for an earlier release", "run `mix samen.automation.convert --apply`, which takes them out again")
    else
      []
    end
  end

  # One that is paused because the contact replied has ended: a reply ends the run of a workflow too.
  defp enrollments(repo, %{enrollment: p}) do
    repo
    |> ids("SELECT #{p}_id::text FROM #{p}_enrollment WHERE #{p}_status IN ('active', 'blocked') OR (#{p}_status = 'paused' AND #{p}_paused_reason IS DISTINCT FROM 'replied') ORDER BY 1")
    |> sentence("enrollment(s) are open (active, blocked or paused), and their sequence has not sent the rest of its emails", "let them finish, or stop them with the `:stop` action of the enrollment")
  end

  defp sequences(repo, %{sequence: p}) do
    repo
    |> ids("SELECT #{p}_id::text FROM #{p}_sequence WHERE #{p}_workflow_id IS NULL AND #{p}_status <> 'archived' AND jsonb_array_length(coalesce(#{p}_steps, '[]'::jsonb)) > 0 ORDER BY 1")
    |> sentence("sequence(s) with emails have no workflow", "run `mix samen.sequences.convert --apply`; it names each one that stays and why, so change those, or archive them")
  end

  defp jobs(repo, worker) do
    case repo.query!("SELECT to_regclass('oban_jobs')::text").rows do
      [[nil]] ->
        []

      _table ->
        repo
        |> ids("SELECT id::text FROM oban_jobs WHERE worker = $1 AND state::text = ANY($2) ORDER BY id", [worker, @unfinished])
        |> sentence("job(s) of #{worker} are not finished", "let 0.9.0 run them")
    end
  end

  defp ids(repo, sql, params \\ []), do: repo.query!(sql, params).rows |> List.flatten()

  defp sentence([], _what, _do), do: []

  defp sentence(ids, what, todo) do
    more = if length(ids) > @named, do: " and #{length(ids) - @named} more", else: ""
    ["#{length(ids)} #{what}: #{todo} (#{ids |> Enum.take(@named) |> Enum.join(", ")}#{more})"]
  end

  defp table(prefixes, role), do: "#{prefixes[role]}_#{role}"
end
