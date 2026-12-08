defmodule Samen.Delivery.LocalSink do
  @moduledoc """
  Dev/test delivery adapter — an HONEST "captured, not delivered" (ADR-014 §2).
  Migrated to `Samen.Delivery.Provider` (ADR-038 §4.2 rename); semantics
  unchanged.

  `LocalSink` does NOT send a real email. It logs the token-only
  `Samen.Delivery.Message` (opaque IDs only — no revealed recipient email) and
  returns `{:ok, %{sink: true, ...}}`. Because the receipt is explicitly tagged
  `sink: true`, a send it "delivers" is provably NOT a real dispatch — the
  captured flag travels with the send's receipt so a reader can never mistake a
  sink capture for a live delivery.

  ## What it keeps

  Besides that token-only log line, the sink keeps the rendered content a send carries on its config (`:subject`,
  `:text_body`, `:html_body` and `:action_link`, which `Samen.Delivery.AuthMailer` threads) in
  `Samen.Delivery.LocalSink.Ring`: a bounded in-memory ring of the newest 50 messages, so a developer can read
  the mail a local app produced (`Samen.Web.Router.samen_dev_mailbox_routes/0`). The content is never logged and
  never persisted. The envelope carries no recipient address (`Samen.Delivery.Message` is token-only), so a kept
  message shows the opaque ids the log line already names, not an address.

  ## NOT an Ash resource (orchestrator decision)

  `LocalSink` is a plain log plus a bounded in-memory ring, NOT an Ash resource and NOT a database table. This
  is deliberate: realizing it as a resource would demand a new per-mount abbrev
  (`dsk`) and a suppression-style abbrev tax on every vertical. A process/log sink
  needs no abbrev registry entry (design.md §Data map note). If a host wants a
  durable capture table it can supply its own adapter; the kernel default stays a
  log.

  `configured?/1` is always `true` — the sink is always "ready" because capturing
  is a local no-network operation. It is selected in `:test` when no adapter is configured, and in development by
  the generated `config/dev.exs` (`config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter:
  Samen.Delivery.LocalSink`). It is never the default in prod (a prod send that "delivered" to a log is exactly
  the lie ADR-014 forbids, so the chokepoint refuses an unconfigured prod adapter rather than falling back to the
  sink), and a production build refuses to start with it configured (`Samen.Delivery.ProdGuard`).
  """
  use Samen.Delivery.Provider

  require Logger

  alias Samen.Delivery.LocalSink.Ring
  alias Samen.Delivery.Message

  @doc "The captured messages, newest first (at most `Samen.Delivery.LocalSink.Ring.capacity/0`)."
  @spec messages() :: [map()]
  def messages, do: Ring.list()

  @doc "One captured message by its id, or `nil`."
  @spec message(term()) :: map() | nil
  def message(id), do: Ring.get(id)

  @impl true
  def configured?(_config), do: true

  @impl true
  def deliver(%Message{} = message, config) do
    kept? = keep(message, config)

    Logger.info(
      "[Samen.Delivery.LocalSink] captured (NOT delivered) send_id=#{message.send_id} " <>
        "org_id=#{message.org_id} to_subscriber_id=#{message.to_subscriber_id} " <>
        "template_id=#{message.template_id}"
    )

    {:ok,
     %{
       sink: true,
       adapter: __MODULE__,
       send_id: message.send_id,
       captured_at: DateTime.utc_now(),
       mailbox: kept?
     }}
  end

  # Only a send that carries rendered content has anything to read; a bare envelope is logged and not kept.
  defp keep(%Message{} = message, config) when is_map(config) do
    if Enum.any?([:subject, :text_body, :html_body], &is_binary(Map.get(config, &1))) do
      entry = %{
        id: message.send_id,
        template: message.template_id,
        org_id: message.org_id,
        to_subscriber_id: message.to_subscriber_id,
        subject: Map.get(config, :subject),
        text_body: Map.get(config, :text_body),
        html_body: Map.get(config, :html_body),
        action_link: Map.get(config, :action_link),
        captured_at: DateTime.utc_now()
      }

      Ring.put(entry) == :ok
    else
      false
    end
  end

  defp keep(_message, _config), do: false
end
