defmodule Samen.Web.TenantActor.Components do
  @moduledoc """
  The ONE denied / unavailable state a converted tenant LiveView renders when `Samen.Web.TenantActor` refused
  to name who is acting (`actor_state` is `:denied`, `:unavailable` or `:below_role`; see `TenantActor.assign_actor/2`).

      <.actor_refused state={@actor_state} title="Contacts" nothing="there are no contacts to show" />

  `:denied` is the honest "no active membership" card (`id="actor-denied"`); `:unavailable` is the error state
  (`id="actor-unavailable"`): the lookup failed, nothing is shown rather than a wrong list; `:below_role` is the page of a person whose role is lower than the page
  needs (`id="actor-below-role"`). None carries data.

  All carry a "Check again" button (`phx-click="retry_actor"`). The event is answered by the guard
  `TenantActor.assign_actor/2` attached (`TenantActor.recheck_event/3`), not by the view: it resolves who acts again and,
  when the person acts, patches the page to its own URL so it loads fresh. (A view's own `retry_load` is blocked while the
  page is refused, which is why this button is not that event.)
  """
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext
  import Samen.UI, only: [button: 1]

  attr :state, :atom, required: true, values: [:denied, :unavailable, :below_role]
  attr :title, :string, required: true, doc: "the plural noun the unavailable heading names (\"Contacts\")"
  attr :nothing, :string, required: true, doc: "what the denied copy says is absent (\"there are no contacts to show\")"

  def actor_refused(%{state: :denied} = assigns) do
    ~H"""
    <div class="wrap">
      <div id="actor-denied" class="gtitle">
        <h3>{gettext("No access")}</h3>
        <span class="lane">{gettext("Your account holds no active membership in this workspace, so %{nothing}.", nothing: @nothing)}</span>
        <.button type="button" phx-click="retry_actor" id="actor-retry">{gettext("Check again")}</.button>
      </div>
    </div>
    """
  end

  def actor_refused(%{state: :below_role} = assigns) do
    ~H"""
    <div class="wrap">
      <div id="actor-below-role" class="gtitle">
        <h3>{gettext("No access")}</h3>
        <span class="lane">{gettext("%{title} needs at least the member role, and yours is below it. An admin of this workspace can change your role.", title: @title)}</span>
        <.button type="button" phx-click="retry_actor" id="actor-retry">{gettext("Check again")}</.button>
      </div>
    </div>
    """
  end

  def actor_refused(%{state: :unavailable} = assigns) do
    ~H"""
    <div class="wrap">
      <div id="actor-unavailable" class="gtitle">
        <h3>{gettext("%{title} unavailable", title: @title)}</h3>
        <span class="lane">{gettext("We couldn't check who you are in this workspace. Nothing is shown rather than a wrong list.")}</span>
        <.button type="button" phx-click="retry_actor" id="actor-retry">{gettext("Try again")}</.button>
      </div>
    </div>
    """
  end
end
