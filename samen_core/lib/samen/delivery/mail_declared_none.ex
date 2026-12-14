defmodule Samen.Delivery.MailDeclaredNone do
  @moduledoc """
  Whether the operator declared that this deployment sends no mail (`MAIL_PROVIDER=none`, which the production
  runtime config turns into `config :samen_core, :mail_declared_none, true`). It defaults to `false`.

  With it set, the sign-up and "forgot password" pages say so and the accounts are made by the administrator with
  the server command (`Samen.Identity.AccountCommand`); `POST /signup` and `POST /reset` create and send nothing.
  This is the only place the flag changes behaviour.
  """

  @doc "True when the operator declared that no mail is sent."
  @spec declared?() :: boolean()
  def declared?, do: Application.get_env(:samen_core, :mail_declared_none, false) == true

  @doc "The sentence the sign-up and reset pages show when `declared?/0`."
  @spec notice() :: String.t()
  def notice,
    do: "This deployment sends no mail, so accounts and passwords are set by the administrator."
end
