defmodule Samen.Delivery.ProdGuard do
  @moduledoc """
  The production boot guard for local mail (the delivery twin of `Samen.Kms.assert_prod_adapter_ready!/2` and
  `Samen.Web.TenantGate.assert_prod_armed!/2`). A production build refuses to start when

    * `Samen.Delivery.LocalSink` is the delivery adapter of any send path (`config :samen_core, :delivery_provider`,
      a per-org override in `:delivery_provider_overrides`, the `EmailWorker` or the marketing `SendWorker`
      adapter), because a send that "delivered" to a log and an in-memory ring is not a delivery; or
    * the development mailbox pages are compiled in or enabled (`config :samen_web, dev_mailbox: true`), because
      they list every captured message, links included, to anyone who can reach the app.

  The refusal is logged in full before it is raised, so a release that fails to start shows readable lines. Dev and
  test never raise. Call it at the framework boot seam, beside the KMS and tenant-gate guards; `env_reader` is a
  test-only seam (default `&Mix.env/0`).
  """
  require Logger

  alias Samen.Delivery.LocalSink
  alias Samen.Delivery.Lifecycle.EmailWorker

  @spec assert_prod_ready!((-> atom())) :: :ok
  def assert_prod_ready!(env_reader \\ &Mix.env/0) do
    if Samen.Kms.prod?(env_reader) do
      if sink_configured?(), do: refuse!(sink_text())
      if Application.get_env(:samen_web, :dev_mailbox, false) == true, do: refuse!(mailbox_text())
    end

    :ok
  end

  @doc "Is the local sink the delivery adapter of any send path?"
  @spec sink_configured?() :: boolean()
  def sink_configured? do
    adapters =
      [
        EmailWorker.resolve_adapter(),
        Application.get_env(:samen_core, Samen.Scopes.Marketing.SendWorker, []) |> Keyword.get(:adapter),
        provider_module(Application.get_env(:samen_core, :delivery_provider))
      ] ++
        for {_org, entry} <- Application.get_env(:samen_core, :delivery_provider_overrides, %{}), do: provider_module(entry)

    LocalSink in adapters
  end

  defp provider_module({module, _config}) when is_atom(module), do: module
  defp provider_module(_), do: nil

  defp refuse!(text) do
    Logger.error(text)
    raise text
  end

  defp sink_text do
    Enum.join(
      [
        "Samen.Delivery refuses to boot: Samen.Delivery.LocalSink is configured as the delivery adapter in production.",
        "The local sink keeps mail in memory and delivers nothing, so every sign-up, verification and reset email " <>
          "would be lost while the app reported it sent.",
        "Fix: configure a real delivery adapter (config :samen_core, :delivery_provider, {MyAdapter, config}) and " <>
          "remove the LocalSink adapter line from config/config.exs, config/prod.exs and config/runtime.exs. " <>
          "Only config/dev.exs and config/test.exs name the sink (docs/guides/byo-esp.md)."
      ],
      "\n\n"
    )
  end

  defp mailbox_text do
    Enum.join(
      [
        "Samen.Delivery refuses to boot: the development mailbox is enabled in production " <>
          "(config :samen_web, dev_mailbox: true).",
        "The mailbox pages list every captured message, including its sign-in, verification and reset links.",
        "Fix: remove `config :samen_web, dev_mailbox: true` from config/config.exs, config/prod.exs and " <>
          "config/runtime.exs. Only config/dev.exs and config/test.exs set it."
      ],
      "\n\n"
    )
  end
end
