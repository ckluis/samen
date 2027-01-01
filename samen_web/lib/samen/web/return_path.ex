defmodule Samen.Web.ReturnPath do
  @moduledoc """
  The ONE rule for a `return_to` a request hands the framework: a same-site path is kept, anything else is the
  caller's default. Used by the sign-in controller (`Samen.Web.Auth.SessionController`), the sign-in 2FA step-up
  (`Samen.Web.Auth.TotpStepUp`), the sign-in through an identity provider (`Samen.Web.Auth.OidcController`) and the workspace
  switcher (`Samen.Web.SessionController`), so they can never disagree about what a safe path is.

  "Same-site" is Phoenix's own rule (`Phoenix.URL.classify_local_path/1`): one leading `/`, never `//`, and no
  backslash or tab directly after the slash (a browser reads either as a second slash; these are the inputs the tests
  cover). `//host`, `https://host`, `/\\host`, `/<tab>/host` and a bare host all answer the default; `/` alone is not a path to keep either.
  """

  @doc "`path` when it is a same-site path with something after the `/`, else `default`."
  @spec safe(term(), default) :: String.t() | default when default: String.t() | nil
  def safe("/" <> rest = path, default) when rest != "" do
    if Phoenix.URL.classify_local_path(path) == :ok, do: path, else: default
  end

  def safe(_other, default), do: default

  # A longer address is not carried: the sign-in page's own address has to stay one a browser and a proxy take.
  @longest 1_500

  @doc """
  The sign-in page at `login`, with the page this request asked for as its `return_to`, so that the person lands there once signed in.
  For somebody who is not signed in and opened a page (`GET`); `login` alone for any other request, for a path that is not a
  same-site one (`safe/2`) and for a page opened over the socket, whose address the server does not see.
  """
  @spec login(String.t(), Plug.Conn.t() | Phoenix.LiveView.Socket.t()) :: String.t()
  def login(login, %Plug.Conn{method: "GET"} = conn) do
    with_return(login, if(conn.query_string in [nil, ""], do: conn.request_path, else: conn.request_path <> "?" <> conn.query_string))
  end

  def login(login, %Phoenix.LiveView.Socket{private: %{connect_info: %Plug.Conn{} = conn}}), do: login(login, conn)
  def login(login, _request), do: login

  @doc false
  # `login` with `return_to` in its query, or `login` alone when `return_to` is not a path to keep (`safe/2`).
  @spec with_return(String.t(), term()) :: String.t()
  def with_return(login, return_to) do
    case kept(return_to) do
      nil -> login
      path -> login <> if(String.contains?(login, "?"), do: "&", else: "?") <> URI.encode_query(%{"return_to" => path})
    end
  end

  @doc false
  # `return_to` when it is a path to carry through the sign-in, else `nil`.
  @spec kept(term()) :: String.t() | nil
  def kept(return_to) when is_binary(return_to) and byte_size(return_to) <= @longest, do: safe(return_to, nil)
  def kept(_return_to), do: nil
end
