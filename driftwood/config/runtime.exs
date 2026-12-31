import Config

# Driftwood — production runtime configuration. A production build takes its endpoint secret from the
# environment (`SECRET_KEY_BASE`) and refuses to start without one; development and test carry fixed
# local values (config/dev.exs, config/test.exs). This is the same prod block `mix samen.gen.app`
# emits (`samen_core/priv/templates/runtime_exs.eex`): FAIL-CLOSED, `fetch_secret!/2` raises a named error.

fetch_secret! = fn var, hint ->
  case System.get_env(var) do
    nil ->
      raise """
      Driftwood is missing the required secret environment variable #{var}.

      The app refuses to boot without it (fail-closed). #{hint}
      """

    "" ->
      raise """
      Driftwood required secret environment variable #{var} is set but EMPTY.

      An empty secret is treated as missing (fail-closed). #{hint}
      """

    value ->
      value
  end
end

if config_env() == :prod do
  # --- endpoint secret (SECRET_KEY_BASE) ------------------------------------------------
  secret_key_base =
    fetch_secret!.(
      "SECRET_KEY_BASE",
      "Generate one with `mix phx.gen.secret` (a >=64-byte random string)."
    )

  # Signs keyset cursors (`page[after]` / `page[before]`); a cursor changed after it was issued is refused. The key is derived from
  # SECRET_KEY_BASE (required above). Rotating SECRET_KEY_BASE invalidates cursors issued before the rotation.
  config :ash,
    keyset_signing_secret: :crypto.mac(:hmac, :sha256, secret_key_base, "ash keyset signing")

  config :driftwood, DriftwoodWeb.Endpoint, secret_key_base: secret_key_base

  # --- uploaded files (SAMEN_FILES_DIR) --------------------------------------------------
  # An absolute path on storage that outlives a deploy. Without it the app starts and the Files page says that it cannot take files.
  files_dir = String.trim(System.get_env("SAMEN_FILES_DIR") || "")

  if files_dir != "" do
    if Path.type(files_dir) != :absolute do
      raise "Driftwood: SAMEN_FILES_DIR must be an absolute path, got #{inspect(files_dir)}."
    end

    config :samen_core, Samen.Files, storage_config: %{root: files_dir, root_must_exist: true}
  end

  # --- virus scanner (SAMEN_FILE_SCANNER) ------------------------------------------------
  # "clamav": a ClamAV you installed as a program of its own; SAMEN_CLAMAV_ADDRESS is its host:port or the path of its socket. "none", or
  # nothing: uploaded files stay locked. A scanner of your own is named in config/config.exs (`Samen.Files.Scanner`); leave this unset then.
  case String.trim(System.get_env("SAMEN_FILE_SCANNER") || "") do
    "" ->
      :ok

    "none" ->
      config :samen_core, Samen.Files, scanner: Samen.Files.Scanner.Reject

    "clamav" ->
      address = String.trim(System.get_env("SAMEN_CLAMAV_ADDRESS") || "")

      if Samen.Files.Scanner.ClamAV.address(address) == {:error, :not_configured} do
        raise "Driftwood: SAMEN_FILE_SCANNER is clamav, so SAMEN_CLAMAV_ADDRESS must be its host:port or the absolute path of its socket."
      end

      config :samen_core, Samen.Files, scanner: Samen.Files.Scanner.ClamAV, scanner_config: %{address: address}

    _other ->
      raise "Driftwood: SAMEN_FILE_SCANNER must be clamav or none. A scanner of your own is named in config/config.exs."
  end
end
