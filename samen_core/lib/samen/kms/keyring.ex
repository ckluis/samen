defmodule Samen.Kms.Keyring do
  @moduledoc """
  The master keys of the managed key store (ADR-057), as the app is given them:

      SAMEN_KMS_MASTER_KEYS="k2:<key>,k1:<key>"

  Each entry is a name (`k` and 1 to 6 digits), a colon and 32 random bytes in URL-safe base64. The first entry is the current
  version: new keys are wrapped under it. The others open what was wrapped under them. `mix samen.kms.generate_master_key`
  makes an entry.

  Outside production an unset variable reads as one published development key. A production build refuses an unset variable
  and refuses that key.

  ## Where a key can be seen

  The variable is read once, then removed from the environment of the running system, so a program the app starts does not
  inherit it. The keyring is held for the life of the node outside every process, behind functions: neither `inspect/2` nor
  the state of a process shows a key, and no refusal quotes any part of the variable. What this cannot hide: the secret store
  of the platform, the environment the operating system gave the process at its start, and a memory dump of it.
  """

  @variable "SAMEN_KMS_MASTER_KEYS"
  @command "mix samen.kms.generate_master_key"
  @held {__MODULE__, :held}
  @name ~r/\Ak[0-9]{1,6}\z/
  @key_bytes 32
  @development :crypto.hash(:sha256, "samen: the published development master key; it protects nothing")

  @enforce_keys [:versions, :lookup]
  defstruct [:versions, :lookup]

  @typedoc "`versions` are the names, the current one first; the keys are reached through `key/2` only."
  @opaque t :: %__MODULE__{versions: [String.t(), ...], lookup: (String.t() -> {:ok, binary()} | :error)}

  @type refusal ::
          {:error,
           :master_keys_missing | :master_keys_malformed | :master_key_wrong_length | :master_key_duplicate | :master_key_development,
           String.t()}

  @doc "The environment variable."
  @spec variable() :: String.t()
  def variable, do: @variable

  @doc "The names, the current version first."
  @spec versions(t()) :: [String.t(), ...]
  def versions(%__MODULE__{versions: versions}), do: versions

  @doc "The key named `version`, or `:error`."
  @spec key(t(), String.t()) :: {:ok, binary()} | :error
  def key(%__MODULE__{lookup: lookup}, version), do: lookup.(version)

  @doc "A new entry for the variable: `name`, a colon and a fresh random key."
  @spec generate_entry(String.t()) :: String.t()
  def generate_entry(name) do
    unless name =~ @name, do: raise(ArgumentError, "a master key is named k1, k2 and so on (k and 1 to 6 digits)")
    name <> ":" <> Base.url_encode64(:crypto.strong_rand_bytes(@key_bytes), padding: false)
  end

  @doc """
  The keyring of this node: the one already held, else the variable, read, checked, held and removed from the environment. A
  refused variable stays where it is, so the next read gives the same refusal. `:env_reader` is the `Samen.Kms.prod?/1` seam.
  """
  @spec load(keyword()) :: {:ok, t()} | refusal()
  def load(opts \\ []) do
    prod? = Samen.Kms.prod?(Keyword.get(opts, :env_reader, &Mix.env/0))

    case held() do
      nil -> read(System.get_env(@variable, ""), prod?)
      keyring -> allowed(keyring, prod?)
    end
  end

  # Two first readers may meet here. The one that empties the variable has put the keyring in place before it does, so a
  # reader that finds the variable empty looks for that keyring again before it reads "not set".
  defp read(text, prod?) do
    found = if text == "", do: held()

    with {:ok, keyring} <- found_or_read(found, text, prod?),
         {:ok, keyring} <- allowed(keyring, prod?) do
      :persistent_term.put(@held, keyring)
      System.delete_env(@variable)
      {:ok, keyring}
    end
  end

  defp found_or_read(%__MODULE__{} = keyring, _text, _prod?), do: {:ok, keyring}
  defp found_or_read(nil, "", false), do: {:ok, build([{"k1", @development}])}
  defp found_or_read(nil, text, _prod?), do: parse(text)

  defp held, do: :persistent_term.get(@held, nil)

  @doc false
  # tests only: the next `load/1` reads the variable again
  @spec forget() :: :ok
  def forget do
    :persistent_term.erase(@held)
    :ok
  end

  @doc "Read a keyring from `text`. `opts[:env_reader]` as in `load/1`; without it the development key is accepted."
  @spec parse(String.t(), keyword()) :: {:ok, t()} | refusal()
  def parse(text, opts \\ []) when is_binary(text) do
    with {:ok, entries} <- entries(String.trim(text)),
         :ok <- distinct(entries) do
      allowed(build(entries), opts[:env_reader] != nil and Samen.Kms.prod?(opts[:env_reader]))
    end
  end

  defp entries(""), do: refuse(:master_keys_missing, "it is not set")

  defp entries(text) do
    text
    |> String.split(",")
    |> Enum.with_index(1)
    |> Enum.reduce_while([], fn {entry, position}, read ->
      case entry(String.trim(entry), position) do
        {:ok, pair} -> {:cont, [pair | read]}
        refusal -> {:halt, refusal}
      end
    end)
    |> case do
      read when is_list(read) -> {:ok, Enum.reverse(read)}
      refusal -> refusal
    end
  end

  # An entry without a good name may be a key on its own, so a refusal says where the entry stands and quotes nothing.
  defp entry(entry, position) do
    with [name, encoded] <- String.split(entry, ":", parts: 2),
         true <- name =~ @name,
         {:ok, key} <- Base.url_decode64(encoded, padding: false) do
      if byte_size(key) == @key_bytes,
        do: {:ok, {name, key}},
        else: refuse(:master_key_wrong_length, "the key of entry #{position} is not #{@key_bytes} bytes long")
    else
      _ -> refuse(:master_keys_malformed, "entry #{position} is not a name (k and 1 to 6 digits), a colon and a key in URL-safe base64")
    end
  end

  defp distinct(entries) do
    {names, keys} = Enum.unzip(entries)

    if Enum.uniq(names) == names and Enum.uniq(keys) == keys,
      do: :ok,
      else: refuse(:master_key_duplicate, "two entries have the same name or the same key")
  end

  defp build(entries) do
    keys = Map.new(entries)
    %__MODULE__{versions: Enum.map(entries, &elem(&1, 0)), lookup: &Map.fetch(keys, &1)}
  end

  defp allowed(keyring, true) do
    if Enum.any?(keyring.versions, &(key(keyring, &1) == {:ok, @development})),
      do: refuse(:master_key_development, "it holds the published development key, which a production build refuses"),
      else: {:ok, keyring}
  end

  defp allowed(keyring, false), do: {:ok, keyring}

  defp refuse(cause, what) do
    {:error, cause,
     "The master keys of the key store cannot be read from #{@variable}: #{what}. The variable is a list such as " <>
       "k2:<key>,k1:<key> with the current key first. `#{@command}` makes a new entry; keep a copy of it outside the " <>
       "database and its backups, because without it every protected field is lost."}
  end

  defimpl Inspect do
    def inspect(keyring, _opts), do: "#Samen.Kms.Keyring<" <> Enum.join(keyring.versions, ", ") <> ">"
  end
end
