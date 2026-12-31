defmodule Samen.RowSecurity do
  @moduledoc """
  The second lock (ADR-066): Postgres itself limits the rows of a table to the organization a transaction names. It is a
  switch, off by default:

      config :samen_core, Samen.RowSecurity, enabled: true

  and one migration (`Samen.RowSecurity.Migration`) that puts the policies on the tables. The repo of the app carries
  `use Samen.RowSecurity.Repo`, which names the rows before each statement. With the switch off nothing here runs. With it on,
  an app that lacks one of the three does not start (`Samen.RowSecurity.Check`). `except: ["abc_table"]` next to `enabled: true`
  names the tables that go without, for an app that turns it on table by table.

  ## Whose rows

  A process works on the rows of one organization, across organizations, or on none. None is the start, and then Postgres
  gives no row of a covered table and takes none.

    * `put_org/1` names the organization for the rest of the process. The pages, the API and the jobs of the framework do it.
    * `with_org/2` names it for one function.
    * `across/2` opens every organization for one function, and says why. It is for work that has no single organization: a
      sign-in that does not know it yet, a nightly job, the operator console.

  The nearest name wins, and a block gives back what was named before it. A process that named nothing takes the
  organization of the actor of an Ash action, and a `Task` takes that of the process that started it.

  Samen's own policies (`Samen.Policy.OrgScope`) stay the first lock and do not change. This one holds when they are left
  out, by `authorize?: false` or by a query that goes round Ash.
  """

  alias Samen.RowSecurity.TestRows

  @rows {__MODULE__, :rows}
  @action {__MODULE__, :action}
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @type rows :: {:org, String.t()} | {:across, String.t()} | :none

  @doc "Whether this app has the second lock on."
  @spec enabled?() :: boolean()
  def enabled?, do: :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:enabled, false) == true

  @doc "The tables this app leaves without the second lock: `except:` of its configuration."
  @spec excepted() :: [String.t()]
  def excepted, do: :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:except, [])

  @doc "Name the organization whose rows this process works on from here. `nil` names none."
  @spec put_org(String.t() | nil) :: :ok
  def put_org(org_id), do: put(org(org_id))

  @doc "Open every organization for the rest of this process, and say why. Only for a process that serves the operator."
  @spec put_across(String.t()) :: :ok
  def put_across(why) when is_binary(why) and why != "", do: put({:across, why})

  @doc "Run `fun` on the rows of one organization. `nil` gives no rows."
  @spec with_org(String.t() | nil, (-> result)) :: result when result: term()
  def with_org(org_id, fun) when is_function(fun, 0), do: with_rows(org(org_id), fun)

  @doc "Run `fun` on the rows of every organization. `why` is for whoever reads the code."
  @spec across(String.t(), (-> result)) :: result when result: term()
  def across(why, fun) when is_binary(why) and why != "" and is_function(fun, 0), do: with_rows({:across, why}, fun)

  @doc "Whose rows this process works on now."
  @spec rows() :: rows()
  def rows, do: declared() || unnamed()

  @doc false
  # the rows a statement gets: what the process named, else the organization of the actor the Ash query carries
  def rows_for(queryable) do
    with nil <- declared(), :none <- actor_rows(actor_of(queryable)), do: unnamed()
  end

  @doc false
  def with_rows(rows, fun) do
    before = Process.get(@rows)
    Process.put(@rows, rows)

    try do
      fun.()
    after
      if before, do: Process.put(@rows, before), else: Process.delete(@rows)
    end
  end

  @doc false
  # tagged, so that a suite with the lock on can tell what the app left behind in the process of a test from a block of the test
  def put(rows) do
    Process.put(@rows, {:kept, rows})
    :ok
  end

  @doc false
  # give back what `Process.get` had, for a caller that keeps it across a callback (a job, a request)
  def named, do: Process.get(@rows)

  @doc false
  def give_back(nil), do: Process.delete(@rows)
  def give_back(rows), do: Process.put(@rows, rows)

  @doc false
  # An Ash action opens its transaction with its actor: the rows of that action, for a process that named none.
  def action_begins(%{metadata: %{actor: actor}}) do
    case actor_rows(actor) do
      :none -> :ok
      rows -> Process.put(@action, rows)
    end

    :ok
  end

  def action_begins(_reason), do: :ok

  @doc false
  def action, do: Process.get(@action)

  @doc false
  def action_ends(nil), do: Process.delete(@action)
  def action_ends(rows), do: Process.put(@action, rows)

  defp org(nil), do: :none

  defp org(org_id) do
    org_id = to_string(org_id)
    if org_id =~ @uuid, do: {:org, String.downcase(org_id)}, else: :none
  end

  defp actor_rows(%{org_id: org_id}) when is_binary(org_id), do: org(org_id)
  defp actor_rows(_), do: :none

  defp actor_of(%{__ash_bindings__: %{context: %{private: %{actor: actor}}}}), do: actor
  # a total over the rows of an Ash query
  defp actor_of(%{from: %{source: %Ecto.SubQuery{query: query}}}), do: actor_of(query)
  defp actor_of(_), do: nil

  defp declared, do: @rows |> Process.get() |> named_rows() || Process.get(@action) || inherited()

  defp named_rows({:kept, rows}), do: if(TestRows.of_a_test?(), do: nil, else: rows)
  defp named_rows(rows), do: rows

  defp unnamed, do: TestRows.rows()

  # `Task` and what builds on it keep the chain of processes that called
  defp inherited do
    :"$callers" |> Process.get([]) |> Enum.find_value(&named_by/1)
  end

  defp named_by(pid) when node(pid) == node() do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        case List.keyfind(dictionary, @rows, 0) || List.keyfind(dictionary, @action, 0) do
          {_, {:kept, rows}} -> rows
          {_, rows} -> rows
          nil -> nil
        end

      nil ->
        nil
    end
  end

  defp named_by(_), do: nil
end
