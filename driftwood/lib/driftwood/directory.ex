defmodule Driftwood.Directory do
  @moduledoc """
  The Driftwood tenant DIRECTORY (ADR-013 §4.2 / §7) — the `{tenant_org_id, name}` list the
  framework workspace switcher + the default-org / name resolution read on a plain tenant/shared
  mount (CRM/Billing/Support/Marketing/Chat), which cannot see the operator namespace itself.

  Each row is an operator-side ACCOUNT `Identity.Org` (Bridge-B): its key is the
  tenant it stands for (`Samen.Identity.AccountRef`), its `name` is the brokerage's display name. This is the SAME
  book of business `Samen.Web.Operator.Reads.accounts/3` assembles, projected to the minimal
  non-PII directory shape the switcher needs. Wired onto the mounts via the
  `org_directory: {Driftwood.Directory, :orgs, []}` label in `DriftwoodWeb.Router`.

  Non-PII: `Org` carries only name/slug/plan (no vault fields), so this is a trusted framework
  read of the operator org's own grouping rows. A failing read RAISES: the framework (`Samen.Web.CurrentOrg.list_orgs/1`) hides the switcher and reports the
  failure by name and exception module, and the operator console's name lookup reports it and shows the id.
  """
  require Ash.Query

  alias Samen.RowSecurity

  @operator_org_id "0f000000-0000-4000-8000-0000000000aa"

  @doc """
  The tenant directory: `[{tenant_org_id, name}, …]` over the operator org's account Orgs, all of them or the ones `opts` asks for.
  Consumed by `Samen.Web.CurrentOrg.list_orgs/1` (the switcher + first-listable default + name).
  """
  @spec orgs(keyword()) :: [{String.t(), String.t()}]
  def orgs(opts \\ []) do
    RowSecurity.with_org(@operator_org_id, fn ->
      Samen.Scopes.Identity.Org
      |> Ash.Query.filter(org_id == ^@operator_org_id and id != ^@operator_org_id)
      |> Samen.Identity.AccountRef.asked(opts)
      |> Ash.read!(authorize?: false)
      |> Samen.Identity.AccountRef.directory()
    end)
  end
end
