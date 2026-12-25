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
  `:text_body`, `:html_body`, `:action_link`, `:from` and `:headers`, which `Samen.Delivery.AuthMailer` threads) in
  `Samen.Delivery.LocalSink.Ring`: a bounded in-memory ring of the newest 50 messages, so a developer can read
  the mail a local app produced (`Samen.Web.Router.samen_dev_mailbox_routes/0`). The content is never logged and
  never persisted. The envelope carries no recipient address (`Samen.Delivery.Message` is token-only), so a kept
  message shows the opaque ids the log line already names, not an address. The receipt's `:content_kept` says
  whether the content was kept (a bare envelope, or a ring that is not running, keeps nothing).

  ## A production build: the sink refuses every send

  In a production build (`Samen.Kms.prod?/1`, the classification the key-store guard uses) `configured?/1` is
  `false` and `deliver/2` answers `{:error, :sink_in_production}`: nothing is captured and nothing is logged as
  captured, whichever sender reached the sink (a configured adapter, a `:fallback_adapter`, or the `:test`
  fallback of `Samen.Delivery.Chokepoint.decide/3`).
  `Samen.Delivery.ProdGuard` is the earlier, readable refusal at boot for the places it reads.

  ## NOT an Ash resource (orchestrator decision)

  `LocalSink` is a plain log plus a bounded in-memory ring, NOT an Ash resource and NOT a database table. This
  is deliberate: realizing it as a resource would demand a new per-mount abbrev
  (`dsk`) and a suppression-style abbrev tax on every vertical. A process/log sink
  needs no abbrev registry entry (design.md §Data map note). If a host wants a
  durable capture table it can supply its own adapter; the kernel default stays a
  log.

  Outside production `configured?/1` is `true`: capturing is a local no-network operation. It is selected in
  `:test` when no adapter is configured, and in development by the generated `config/dev.exs`
  (`config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Samen.Delivery.LocalSink`).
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
  def configured?(config), do: not production?(config)

  @impl true
  def capabilities, do: [:headers]

  @impl true
  def deliver(%Message{} = message, config) do
    if production?(config), do: {:error, :sink_in_production}, else: capture(message, config)
  end

  # The env_reader seam is honoured only in a test build of samen_core; every other build reads the real environment.
  @env_seam? Mix.env() == :test

  defp production?(config) do
    reader =
      if @env_seam? and is_map(config), do: Map.get(config, :env_reader, &Mix.env/0), else: &Mix.env/0

    Samen.Kms.prod?(reader)
  end

  defp capture(%Message{} = message, config) do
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
       content_kept: kept?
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
        from: Map.get(config, :from),
        headers: Map.get(config, :headers, []),
        captured_at: DateTime.utc_now()
      }

      case Ring.put(entry) do
        :ok ->
          true

        {:error, :unavailable} ->
          Logger.warning(
            "[Samen.Delivery.LocalSink] content NOT kept (the mail ring is not running) send_id=#{message.send_id}"
          )

          false
      end
    else
      false
    end
  end

  defp keep(_message, _config), do: false
end
