defmodule Samen.Delivery.ProdGuard do
  @moduledoc """
  The early, readable refusal at boot for local mail (the delivery twin of `Samen.Kms.assert_prod_adapter_ready!/2`
  and `Samen.Web.TenantGate.assert_prod_armed!/2`). A production build, classified as the key-store guard
  classifies it (`Samen.Kms.prod?/1`), refuses to start when one of the places the guard reads names the local sink:

    * `config :samen_core, :delivery_provider` (the host default) or an entry of `:delivery_provider_overrides`;
    * the `adapter` of `Samen.Delivery.Lifecycle.EmailWorker` or of `Samen.Scopes.Marketing.SendWorker`;
    * `config :samen_core, :delivery_env` set to `:test`, which sends every unconfigured send to the sink; or

  when the development mailbox flag is set (`config :samen_web, dev_mailbox: true`), because the mailbox pages list
  every captured message, links included.

  This guard reads those places only. Other senders name their own adapter (the sequence, notification, automation
  and chat workers, the digest and the support reply handler pass a `:fallback_adapter`); the guarantee that covers
  every sender is the sink's own: in a production build `Samen.Delivery.LocalSink` is not configured and refuses
  every send, so no mail is captured or reported delivered whichever way it was reached.

  The refusal is logged in full before it is raised, so a release that fails to start shows readable lines. Dev and
  test never raise. Call it at the framework boot seam, beside the KMS and tenant-gate guards; `env_reader` is a
  test-only seam (default `&Mix.env/0`).
  """
  require Logger

  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink

  @doc "Refuses a production build that would keep mail to itself (see the module documentation). An app calls it when it starts."
  @spec assert_prod_ready!((-> atom())) :: :ok
  def assert_prod_ready!(env_reader \\ &Mix.env/0) do
    if Samen.Kms.prod?(env_reader) do
      case sink_findings() do
        [] -> :ok
        found -> refuse!(sink_text(found))
      end

      if Application.get_env(:samen_web, :dev_mailbox, false) == true, do: refuse!(mailbox_text())
    end

    :ok
  end

  @doc "Is the local sink named by any place this guard reads?"
  @spec sink_configured?() :: boolean()
  def sink_configured?, do: sink_findings() != []

  @doc "Which settings name the local sink (empty when none does)."
  @spec sink_findings() :: [String.t()]
  def sink_findings do
    [
      {"the adapter of Samen.Delivery.Lifecycle.EmailWorker (app :samen_core)",
       Application.get_env(:samen_core, EmailWorker, []) |> Keyword.get(:adapter)},
      {"the adapter of Samen.Scopes.Marketing.SendWorker (app :samen_core)",
       Application.get_env(:samen_core, Samen.Scopes.Marketing.SendWorker, []) |> Keyword.get(:adapter)},
      {":delivery_provider (app :samen_core)", provider_module(Application.get_env(:samen_core, :delivery_provider))}
    ]
    |> Kernel.++(
      for {org, entry} <- Application.get_env(:samen_core, :delivery_provider_overrides, %{}),
          do: {":delivery_provider_overrides for #{inspect(org)} (app :samen_core)", provider_module(entry)}
    )
    |> Enum.filter(fn {_, adapter} -> adapter == LocalSink end)
    |> Enum.map(&elem(&1, 0))
    |> Kernel.++(
      if Application.get_env(:samen_core, :delivery_env) == :test,
        do: [":delivery_env is :test (app :samen_core), which sends every unconfigured send to the sink"],
        else: []
    )
  end

  defp provider_module({module, _config}) when is_atom(module), do: module
  defp provider_module(_), do: nil

  defp refuse!(text) do
    Logger.error(text)
    raise text
  end

  defp sink_text(found) do
    Enum.join(
      [
        "Samen.Delivery refuses to boot: a production setting routes mail to Samen.Delivery.LocalSink.",
        "Found: " <> Enum.join(found, "; ") <> ".",
        "The local sink keeps mail in memory and delivers nothing. A delivery adapter other than the local sink must " <>
          "be named there (and :delivery_env must not be :test), or no sign-up, verification or reset mail reaches anyone."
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
        "Remove that setting from the production configuration: only a development or test build sets it."
      ],
      "\n\n"
    )
  end
end
