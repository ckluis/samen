defmodule Samen.HostDomains do
  @moduledoc """
  The host's domain registry: the Ash domains the samen_core verifiers, catalog, MCP surface, data map and
  erasure sweeps discover resources from. A host sets it in `config/config.exs`:

      config :samen_core, :host_domains, [MyApp.Billing, MyApp.Vertical]

  It is NOT `:ash_domains`. `:samen_core, :ash_domains` is Ash's own key for the `:samen_core` application:
  `Ash.Resource.verify` reads it while samen_core's resources compile as a dependency of the host, and a host
  domain that is not compiled yet then raises `... is not a Spark DSL module` (nine warning blocks per host
  build) and the domain-inclusion check is skipped. samen_core's own build still runs that check against its own
  `:ash_domains`. A host's OWN `config :my_app, ash_domains: [...]` is unchanged (Ash's convention for the host).

  An app that has its list under `:samen_core, :ash_domains` only is refused with the name of the right key: an empty registry would hide every
  resource from the verifiers.
  """

  @doc "The registered host domains (de-duplicated, in order). `[]` only when nothing is configured at all."
  @spec registry() :: [module()]
  def registry do
    case Application.fetch_env(:samen_core, :host_domains) do
      {:ok, domains} when is_list(domains) -> Enum.uniq(domains)
      _ -> unset!()
    end
  end

  defp unset! do
    if Application.get_env(:samen_core, :ash_domains, []) == [] do
      []
    else
      raise ArgumentError,
            "`config :samen_core, :host_domains` is not set, and `config :samen_core, :ash_domains` is. That key is Ash's own and nothing of " <>
              "Samen reads it: rename it to `:host_domains` in config/config.exs"
    end
  end
end
