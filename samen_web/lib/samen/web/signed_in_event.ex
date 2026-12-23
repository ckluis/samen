defmodule Samen.Web.SignedInEvent do
  @moduledoc """
  The product event `session.signed_in` of the framework web layer (`Samen.Analytics`): a person works in an organisation
  they BELONG to. It counts as that organisation's activity (the operator's health score reads it), so it is recorded only
  for an organisation the session's person is authorised for (`Samen.Web.CurrentOrg.authorized_orgs/2`), never for one a
  request merely names, and not for an operator who acts in a customer's account.

    * `signed_in/2`: a sign-in (password, second factor, OIDC) of a person with exactly one organisation;
    * `switched/3`: the switch to an organisation (`Samen.Web.SessionController`), which is also the first choice of a
      person with several.

  Best-effort: a failed lookup records nothing and never affects the sign-in or the switch.
  """

  alias Samen.Web.{CurrentOrg, Mount}

  @doc "Record the sign-in `conn` has just started, on the identity mount `mount`. Returns `conn`."
  @spec signed_in(Plug.Conn.t(), Mount.t()) :: Plug.Conn.t()
  def signed_in(conn, %Mount{} = mount) do
    with [org_id] <- CurrentOrg.authorized_orgs(mount, Plug.Conn.get_session(conn)), do: record(org_id)
    conn
  end

  @doc "Record the switch to `org_id`. `mount` is `nil` where the host's `samen_session_routes` names no identity mount."
  @spec switched(Plug.Conn.t(), Mount.t() | nil, String.t()) :: Plug.Conn.t()
  def switched(conn, nil, _org_id), do: conn

  def switched(conn, %Mount{} = mount, org_id) do
    if org_id in CurrentOrg.authorized_orgs(mount, Plug.Conn.get_session(conn)), do: record(org_id)
    conn
  end

  defp record(org_id), do: Samen.Analytics.Sources.session_signed_in(org_id)
end
