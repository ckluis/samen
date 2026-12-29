defmodule Samen.Web.Settings.AccountDeletedLive do
  @moduledoc false
  # What somebody sees after they deleted their account (`<settings>/account-deleted`). Nobody is signed in here; the page says the same to everybody.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  @impl true
  def mount(_params, session, socket), do: {:ok, Samen.Web.Live.assign_mount(socket, session, account: false)}

  @doc "The page's path for `mount`."
  @spec path(Samen.Web.Mount.t()) :: String.t()
  def path(mount), do: "#{Samen.Web.Mount.label(mount, :settings_path, "/settings")}/account-deleted"

  @impl true
  def render(assigns) do
    ~H"""
    <div id="account-deleted" class="wrap" style="max-width:420px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("The account is deleted")}</h2>
        <p style="margin:0;color:var(--muted)">{gettext("You are signed out everywhere. Your name and addresses are being erased.")}</p>
      </div>
    </div>
    """
  end
end
