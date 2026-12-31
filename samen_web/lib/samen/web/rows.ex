defmodule Samen.Web.Rows do
  @moduledoc """
  Whose rows a page works on, for the second lock of the database (`Samen.RowSecurity`, ADR-066): the organization the
  page shows, or every organization on the console of the operator. Nothing here decides who may see what; that is
  `Samen.Web.CurrentOrg` and `Samen.Web.Operator.Authz`, whose answer is named here.
  """

  alias Samen.RowSecurity
  alias Samen.Web.Mount

  @doc "The console of the operator works across organizations. Any other page names its own when it is resolved."
  @spec of_mount(Mount.t() | nil) :: :ok
  # text: for whoever reads the code
  def of_mount(%Mount{scope_kind: kind}) when kind in [:operator, :aggregate], do: RowSecurity.put_across("the console of the operator")
  def of_mount(_mount), do: :ok

  @doc "Name the organization a page resolved to, and give it back. The console keeps what it has."
  @spec of_org(org, Mount.t() | nil) :: org when org: String.t() | nil
  def of_org(org_id, %Mount{scope_kind: kind}) when kind in [:operator, :aggregate], do: org_id

  def of_org(org_id, _mount) do
    RowSecurity.put_org(org_id)
    org_id
  end
end
