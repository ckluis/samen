defmodule Samen.Delivery.MailDeclaredNone do
  @moduledoc """
  Whether this deployment declares that it sends no mail: `config :samen_core, :mail_declared_none, true` (default
  `false`).

  With it set, the sign-up page and the "forgot password" page say so and that the administrator sets accounts and
  passwords, and show no form; the sign-up page and the code page offer no new link or code; and `POST /signup`,
  `POST /reset`, `POST /verify/resend` and `POST /verify/code/resend` create, mint and send nothing. Accounts are made
  and passwords set with the server commands (`Samen.Identity.AccountCommand`). This is the only place the flag
  changes behaviour. Invitations are not covered by it.
  """

  @doc "True when the operator declared that no mail is sent."
  @spec declared?() :: boolean()
  def declared?, do: Application.get_env(:samen_core, :mail_declared_none, false) == true

  @doc "The sentence the sign-up and reset pages show when `declared?/0`."
  @spec notice() :: String.t()
  def notice,
    do: "This deployment sends no mail, so accounts and passwords are set by the administrator."
end
