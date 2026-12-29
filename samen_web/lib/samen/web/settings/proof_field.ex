defmodule Samen.Web.Settings.ProofField do
  @moduledoc false
  # What the pages of a person's own account share. `proof_field/1` is the one field in which a signed-in person proves again that it is them (`Samen.Identity.Reauth.asks/1`): the current password, or a
  # code when two-factor is on. It is posted as `<form>[proof]`.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  attr(:mount, Samen.Web.Mount, required: true)

  @doc "The links from the security page to the two other pages of one's own account."
  def account_links(assigns) do
    ~H"""
    <br />
    <a href={Samen.Web.Settings.EmailLive.path(@mount)} id="security-email-link">{gettext("Change your sign-in address →")}</a>
    <br />
    <a href={Samen.Web.Settings.DeleteAccountLive.path(@mount)} id="security-delete-account-link">{gettext("Delete your account →")}</a>
    """
  end

  attr(:form, :string, required: true)
  attr(:asks, :atom, required: true)

  def proof_field(assigns) do
    ~H"""
    <div class="field">
      <label for={"#{@form}-proof"}>{if @asks == :code, do: gettext("Authenticator or recovery code"), else: gettext("Current password")}</label>
      <input
        type={if @asks == :code, do: "text", else: "password"}
        id={"#{@form}-proof"}
        name={"#{@form}[proof]"}
        autocomplete={if @asks == :code, do: "one-time-code", else: "current-password"}
        required
      />
    </div>
    """
  end
end
