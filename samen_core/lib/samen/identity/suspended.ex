defmodule Samen.Identity.Suspended do
  @moduledoc """
  Which organizations are suspended. The operator of an app suspends an account on its page of the console (`Identity.Org`, actions `:suspend` and
  `:resume`).

  In a suspended organization nobody is an active member: `Samen.Auth.OrgActor.active_memberships/3` leaves its rows out, and every way in asks there: the
  pages, an API key, a workflow and the person who approves. A marketing email, of a campaign or a single one, waits, and so do the digests and the notification mails. A webhook that was queued before
  still leaves. Nothing is deleted, no session is ended (a person may belong to other organizations), and when the suspension is lifted everything is as it
  was: the runs of the workflows that were held go on (`Samen.Automation.ReleaseResumed`).
  """

  require Ash.Expr
  require Ash.Query

  alias Samen.Identity.ActiveMember
  alias Samen.RowSecurity
  alias Samen.Suite.Names

  @doc """
  The ids of `org_ids` that are suspended, read through the `Org` next to the membership resource `membership`. An app with a membership of
  another shape, or whose table has no such column yet, has none. `{:error, reason}` when the read failed.
  """
  @spec among(module(), [String.t()]) :: {:ok, [String.t()]} | {:error, term()}
  def among(_membership, []), do: {:ok, []}

  def among(membership, org_ids) do
    RowSecurity.across("which of these organizations are suspended", fn ->
      if org = with_suspension(membership) do
        org
        |> Ash.Query.filter(id in ^org_ids and not is_nil(suspended_at))
        |> Ash.Query.select([:id])
        # authz-scope: authorization-boundary read, which of the organizations a person or key asks about are closed to everybody
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, rows} -> {:ok, Enum.map(rows, & &1.id)}
          {:error, reason} -> {:error, reason}
        end
      else
        {:ok, []}
      end
    end)
  end

  @doc false
  # Whether `org_id` is suspended, for a job that acts for an organization and for no person of it. The organizations are next to the memberships
  # `ActiveMember` was told about, else in the framework's suite; an app with neither has none that is suspended.
  @spec closed(String.t()) :: {:ok, boolean()} | {:error, term()}
  def closed(org_id) do
    case ActiveMember.seam() do
      membership when is_atom(membership) and not is_nil(membership) -> membership
      _function_or_none -> if Names.runs?(Samen.Scopes.Identity), do: Samen.Scopes.Identity.Membership
    end
    |> case do
      nil -> {:ok, false}
      membership -> with {:ok, ids} <- among(membership, [org_id]), do: {:ok, ids != []}
    end
  end

  @doc false
  # the query of the membership resource `membership` without the rows of suspended organizations, in the same read
  @spec without(Ash.Query.t() | module(), module()) :: Ash.Query.t()
  def without(query, membership) do
    case with_suspension(membership) do
      nil -> Ash.Query.new(query)
      org -> Ash.Query.filter(query, not (^suspended_row(org)))
    end
  end

  # `exists(Org, …)` for an `Org` known at run time: the expression language takes only a module that is written out
  defp suspended_row(org) do
    %Ash.Query.Exists{path: [], at_path: [], related?: false, resource: org, expr: Ash.Expr.expr(id == parent(org_id) and not is_nil(suspended_at))}
  end

  # the `Org` next to the membership, when its table says since when it is suspended
  defp with_suspension(membership) do
    org = membership |> Module.split() |> Enum.drop(-1) |> org()
    if org && Ash.Resource.Info.attribute(org, :suspended_at), do: org
  end

  defp org([]), do: nil

  defp org(namespace) do
    module = namespace |> Module.concat() |> Names.resource(Org)
    if Ash.Resource.Info.resource?(module), do: module
  end
end
