defmodule Samen.Web.SuspendedHint do
  @moduledoc false
  # What a page without a workspace adds: a suspended organization (`Samen.Identity.Suspended`) is open to nobody, and is not listed.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  def suspended_hint(assigns) do
    ~H"""
    <p id="suspended-hint" style="margin:6px 0 0;color:var(--muted)">{gettext("A workspace that was suspended is not listed here. The company that runs this app can tell you why.")}</p>
    """
  end
end
