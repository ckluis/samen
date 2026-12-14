defmodule Mix.Tasks.Samen.Smoke.Postmark do
  @moduledoc """
  ADR-038 §7.4 — the operator-added, NO-CREDENTIAL Postmark real-HTTP smoke
  lane (T27 owns this task). Postmark's real API accepts the public literal
  server token `POSTMARK_API_TEST`: requests validate and return success, and
  NOTHING is delivered.

  Gated by `SAMEN_POSTMARK_SMOKE=1` (never runs in `ci.sh`/`ci-fast.sh` — an
  offline machine must not flake the default suites). Prints and exit-codes
  exactly one of three terminal states:

    * `POSTMARK-SMOKE: PASSED` — real HTTP round-trip to `api.postmarkapp.com`
      succeeded (exit 0).
    * `POSTMARK-SMOKE: SKIPPED (offline: <reason>)` — a connect/DNS failure was
      detected (exit 0 — an HONEST skip, never reported as passed).
    * `POSTMARK-SMOKE: FAILED (<reason>)` — the API was reachable but the
      adapter's request/response handling is wrong (exit 1).

  The request is the rendered `:email_verify` mail (no real address, no project or owner name).

  The task refuses to run (`POSTMARK-SMOKE: REFUSED`) when the app configures a delivery provider itself
  (`config :samen_core, :delivery_provider`, or `:delivery_provider_overrides`): the send would go through that
  provider, not the test token.

  Usage: `SAMEN_POSTMARK_SMOKE=1 mix samen.smoke.postmark`
  """
  use Mix.Task

  @shortdoc "Postmark POSTMARK_API_TEST no-credential smoke (SAMEN_POSTMARK_SMOKE=1)"

  @impl Mix.Task
  def run(_args) do
    if System.get_env("SAMEN_POSTMARK_SMOKE") == "1" do
      Mix.Task.run("app.start")
      do_smoke()
    else
      Mix.shell().info(
        "POSTMARK-SMOKE: SKIPPED (gate not set — set SAMEN_POSTMARK_SMOKE=1 to run this lane)"
      )
    end
  end

  # Sends the rendered `:email_verify` mail (subject, text and HTML bodies of `Samen.Delivery.Rendering.auth_content/3`
  # with a placeholder code and token) through the delivery chokepoint to `SamenPostmark.Provider`, from and to example.com addresses.
  defp do_smoke do
    if app_provider_configured?() do
      Mix.shell().info(
        "POSTMARK-SMOKE: REFUSED (this app configures a delivery provider: `config :samen_core, :delivery_provider` or " <>
          ":delivery_provider_overrides is set, and the smoke would send through it. Run the smoke where none is set.)"
      )

      exit({:shutdown, 1})
    end

    send_smoke()
  end

  defp app_provider_configured? do
    Application.get_env(:samen_core, :delivery_provider) != nil or
      Application.get_env(:samen_core, :delivery_provider_overrides, %{}) not in [nil, %{}]
  end

  defp send_smoke do
    {subject, text_body, html_body} =
      Samen.Delivery.Rendering.auth_content(:email_verify, "smoke-placeholder-token",
        code: "000000",
        base_url: "https://app.example.com"
      )

    config = %{
      server_token: "POSTMARK_API_TEST",
      from: "sender@example.com",
      subject: subject,
      text_body: text_body,
      html_body: html_body,
      resolve_recipient: fn _message -> {:ok, "recipient@example.com"} end,
      transport: fn request ->
        response = SamenPostmark.Transport.live(request)
        Mix.shell().info("POSTMARK-SMOKE: response #{inspect(response)}")
        response
      end
    }

    message = %Samen.Delivery.Message{
      send_id: Ecto.UUID.generate(),
      org_id: Ecto.UUID.generate(),
      to_subscriber_id: Ecto.UUID.generate(),
      template_id: "email_verify"
    }

    # through the delivery chokepoint, like every send; the adapter is the provider of this one call
    {provider_config, content} = Map.split(config, [:server_token, :from, :transport])

    Samen.Delivery.Chokepoint.send(message,
      env: :prod,
      fallback_adapter: SamenPostmark.Provider,
      fallback_config: provider_config,
      content: content
    )
    |> report()
  end

  defp report({:ok, %{provider_message_id: id}}) do
    Mix.shell().info("POSTMARK-SMOKE: PASSED (MessageID #{id})")
  end

  defp report({:error, {:postmark_error, status, code, msg}}) do
    Mix.shell().info("POSTMARK-SMOKE: FAILED (status=#{status} ErrorCode=#{code} Message=#{inspect(msg)})")
    exit({:shutdown, 1})
  end

  defp report({:error, reason}) do
    if offline_reason?(reason) do
      Mix.shell().info("POSTMARK-SMOKE: SKIPPED (offline: #{inspect(reason)})")
    else
      Mix.shell().info("POSTMARK-SMOKE: FAILED (#{inspect(reason)})")
      exit({:shutdown, 1})
    end
  end

  # Robust to the exact transport-error shape (Mint/Finch wrap differently
  # across versions) — pattern-match the common atoms, fall back to a string
  # scan of the inspected reason for the network-failure vocabulary.
  defp offline_reason?(reason) do
    text = inspect(reason) |> String.downcase()

    Enum.any?(
      ~w(nxdomain timeout econnrefused closed non_existing_domain enetunreach ehostunreach),
      &String.contains?(text, &1)
    )
  end
end
