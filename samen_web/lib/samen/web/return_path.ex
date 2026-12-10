defmodule Samen.Web.ReturnPath do
  @moduledoc """
  The ONE rule for a `return_to` a request hands the framework: a same-site path is kept, anything else is the
  caller's default. Used by the sign-in controller (`Samen.Web.Auth.SessionController`), the sign-in 2FA step-up
  (`Samen.Web.Auth.TotpStepUp`) and the workspace switcher (`Samen.Web.SessionController`), so the three can never
  disagree about what a safe path is.

  "Same-site" is Phoenix's own rule (`Phoenix.URL.classify_local_path/1`): one leading `/`, never `//`, and no
  backslash or tab directly after the slash (a browser reads either as a second slash; these are the inputs the tests
  cover). `//host`, `https://host`, `/\\host`, `/<tab>/host` and a bare host all answer the default; `/` alone is not a path to keep either.
  """

  @doc "`path` when it is a same-site path with something after the `/`, else `default`."
  @spec safe(term(), String.t()) :: String.t()
  def safe("/" <> rest = path, default) when rest != "" do
    if Phoenix.URL.classify_local_path(path) == :ok, do: path, else: default
  end

  def safe(_other, default), do: default
end
