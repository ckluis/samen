defmodule Samen.Web.Billing.Live do
  @moduledoc """
  Shared Billing LiveView helpers: mount assignment + the host-agnostic Billing sidebar
  (workspace branding from `mount.labels`, defaults neutral). Same ADR-009 pattern as
  `Samen.Web.CRM.Live`.
  """
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [switcher: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount

  defdelegate assign_mount(socket, session), to: Samen.Web.Live

  @doc """
  Whether write AFFORDANCES (New/Edit/Delete buttons, modals' submit paths) are
  OFFERED on this mount — tenant plane only (the ADR-011 §6.3 posture, same as
  `Samen.Web.CRM.Live.writable?/1`: an operator does not author into a tenant's data).

  This is UX, not enforcement: the kernel enforces regardless (OrgScope + the admin
  role gates on the Billing config writes; `Samen.Pii.WriteGuard` rejects an
  operator-plane plaintext write to the vaulted Customer billing_name/billing_email
  at the Ash write path — MC-1 / Invariant L1). Hiding the affordance never
  substitutes for the write-path red-path tests.
  """
  def writable?(%Mount{plane: %{kind: :operator}}), do: false
  def writable?(_), do: true

  @doc false
  # An amount of `invoice` as a page shows it: in the currency of the invoice, whatever the others are in.
  @spec invoice_amount(map(), integer() | nil) :: String.t()
  def invoice_amount(invoice, cents), do: Samen.Format.cents(cents || 0, currency: currency(Map.get(invoice, :currency)))

  defp currency(code) when is_binary(code) and code != "", do: String.upcase(code)
  defp currency(_none), do: "USD"

  @doc """
  Who acts when a billing page starts a payment: `{actor | nil, failed?}`, the tenant actor `Samen.Billing.Checkout` and
  `Samen.Billing.PaymentMethod` judge by its role.

    * ARMED mount: the person and role of `scope`, resolved from the session on this event or navigation.
    * DISARMED development posture: the `?user=` / `:current_user_id` seam names the person and their membership gives the
      role; nobody named, or no membership, is no actor.
    * An operator looking at a tenant's page never acts.

  `failed?` says that the lookup itself failed: nobody acts then either, and the page says it could not check.
  """
  def acting(socket, org_id, %Samen.Scope{actor: acting}) do
    mount = socket.assigns.samen_mount

    cond do
      mount.plane.kind == :operator -> {nil, false}
      CurrentOrg.tenant_gate_armed?(mount) -> {tenant_actor(acting.id, org_id, acting.role), false}
      true -> dev_actor(mount, org_id, socket.assigns[:user_id])
    end
  end

  defp dev_actor(mount, org_id, user_id) when is_binary(user_id) do
    case Samen.Web.Settings.Reads.actor_in_org(mount, org_id, {:dev, user_id}) do
      {:ok, %{id: id, role: role}} -> {tenant_actor(id, org_id, role), false}
      {:error, :unavailable} -> {nil, true}
      _none -> {nil, false}
    end
  end

  defp dev_actor(_mount, _org_id, _user_id), do: {nil, false}

  defp tenant_actor(id, org_id, role), do: %{id: id, org_id: org_id, role: role, kind: :tenant, plane: :tenant}

  attr :mount, Mount, required: true
  attr :org_id, :string, default: nil
  attr :active, :atom, default: nil
  attr :return_to, :string, default: nil

  def billing_sidebar(assigns) do
    ~H"""
    <.sidebar
      title={CurrentOrg.name(@mount, @org_id)}
      subtitle={gettext("Billing")}
      logo={Mount.label(@mount, :glyph, "S")}
      logo_style={Mount.label(@mount, :billing_logo_style, "background:linear-gradient(150deg,#5B21B6,#7C3AED)")}
    >
      <:switcher>
        <.switcher mount={@mount} org_id={@org_id} return_to={@return_to} compact />
      </:switcher>
      <:search :if={surface_mounted?(mounted_surfaces(@mount), :search)}>
        <.search_box org_id={@org_id} placeholder={gettext("Search customers, invoices…")} />
      </:search>

      <.module_nav mount={@mount} org_id={@org_id} active={@active}>
        <:extra><.host_nav_extra mount={@mount} org_id={@org_id} /></:extra>
      </.module_nav>

      <:footer>
        <.account_footer mount={@mount} org_id={@org_id} av_style="background:#EDE9FE;color:#5B21B6" initials="S" />
      </:footer>
    </.sidebar>
    """
  end
end
