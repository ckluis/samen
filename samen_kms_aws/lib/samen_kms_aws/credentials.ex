defmodule SamenKmsAws.Credentials do
  @moduledoc """
  What a request to Amazon is signed with. By default it is read from the environment at every request: `AWS_ACCESS_KEY_ID`,
  `AWS_SECRET_ACCESS_KEY` and, for temporary credentials, `AWS_SESSION_TOKEN`.

  An app whose platform gives it a role names a function instead, which returns the credentials that are valid now:

      config :samen_kms_aws, :credentials, {MyApp.AwsRole, :credentials, []}

  It returns `{:ok, %{access_key_id: id, secret_access_key: secret, session_token: token_or_nil}}`. This package does not ask the
  metadata address of a machine or a container for a role itself.

  The secret and the session token are kept behind functions: `inspect/2` shows neither, and no error carries them.
  """

  @enforce_keys [:access_key_id, :secret_access_key, :session_token]
  defstruct [:access_key_id, :secret_access_key, :session_token]

  @opaque t :: %__MODULE__{access_key_id: String.t(), secret_access_key: (-> String.t()), session_token: (-> String.t() | nil)}

  @doc "The credentials to use now. `:not_configured` when there are none, `:aws_credentials_unavailable` when the app's function gives none."
  @spec load() :: {:ok, t()} | {:error, :not_configured | :aws_credentials_unavailable}
  def load do
    case Application.get_env(:samen_kms_aws, :credentials) do
      nil -> build(System.get_env("AWS_ACCESS_KEY_ID"), System.get_env("AWS_SECRET_ACCESS_KEY"), System.get_env("AWS_SESSION_TOKEN"), :not_configured)
      {module, function, args} -> ask(module, function, args)
      _other -> {:error, :aws_credentials_unavailable}
    end
  end

  # what the function raises or returns may hold a credential, so neither goes any further
  defp ask(module, function, args) do
    case apply(module, function, args) do
      {:ok, %{access_key_id: id, secret_access_key: secret} = given} -> build(id, secret, Map.get(given, :session_token), :aws_credentials_unavailable)
      _ -> {:error, :aws_credentials_unavailable}
    end
  rescue
    _ -> {:error, :aws_credentials_unavailable}
  catch
    _, _ -> {:error, :aws_credentials_unavailable}
  end

  defp build(id, secret, token, _missing) when is_binary(id) and id != "" and is_binary(secret) and secret != "" and (is_binary(token) or is_nil(token)) do
    token = if token == "", do: nil, else: token
    {:ok, %__MODULE__{access_key_id: id, secret_access_key: fn -> secret end, session_token: fn -> token end}}
  end

  defp build(_id, _secret, _token, missing), do: {:error, missing}

  @doc "The access key id, the secret and the session token (`nil` without one), for the signature."
  @spec reveal(t()) :: {String.t(), String.t(), String.t() | nil}
  def reveal(%__MODULE__{} = c), do: {c.access_key_id, c.secret_access_key.(), c.session_token.()}

  defimpl Inspect do
    def inspect(_credentials, _opts), do: "#SamenKmsAws.Credentials<>"
  end
end
