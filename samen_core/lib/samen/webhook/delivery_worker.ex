defmodule Samen.Webhook.DeliveryWorker do
  @moduledoc false
  # Oban worker for durable outbound webhook delivery (doc §external-surface;
  # plan T3.13).
  #
  # ## At-least-once delivery
  #
  # `perform/1` receives the delivery job args and:
  #
  #   1. Loads the webhook endpoint row (URL + encrypted signing secret).
  #   2. Reveals the signing secret through the vault chokepoint.
  #   3. Signs the body (already serialized at enqueue time) via `Samen.Webhook.Signer`.
  #   4. Posts to the endpoint URL over HTTP.
  #   5. Returns `:ok` on HTTP 2xx, `{:error, reason}` otherwise (triggers Oban
  #      retry with capped exponential backoff).
  #
  # ## Capped exponential backoff + DLQ
  #
  # Uses Oban's built-in backoff schedule: `max_attempts: 20` covers approximately
  # 6 hours of exponential backoff (base 15s, `2^attempt - 1` seconds). After 20
  # attempts Oban moves the job to `:discarded` state — the Samen DLQ bucket.
  # Monitor `SELECT * FROM oban_jobs WHERE queue = 'webhooks_out' AND state = 'discarded'`.
  #
  # ## Per-event idempotency keys
  #
  # The job args include an `idempotency_key` (unique-per-event UUID). The Oban
  # `unique` option is set to `[fields: [:args], keys: [:idempotency_key], period: 86_400]`
  # (24-hour window). Redelivery of the same event (same idempotency_key) within 24
  # hours is a no-op (`:ok` from the conflicting insert, job not enqueued again).
  #
  # > Note: Oban (2.23) requires `:keys` to be a list of ATOMS — `keys: [:idempotency_key]`.
  # > The atom keys are matched against the JSON-encoded args at enqueue time. (The
  # > Gate-3 housekeeping note suggested a string form, but Oban rejects strings at
  # > compile time, so the atom form is authoritative — the moduledoc now matches it.)
  #
  # ## Payload allowlist
  #
  # The payload is serialized to JSON at enqueue time by `Samen.Webhook.Payload.build/3`
  # + `Payload.encode/1`. The serialized body is stored in the job args as `"body"`.
  # The delivery worker NEVER re-fetches the record — it delivers the already-allowlisted
  # body verbatim. This ensures:
  #
  #   * The payload is frozen at delivery-time (no TOCTOU between enqueue and delivery).
  #   * The delivery worker has NO access to PII beyond the already-masked `"••••"` strings
  #     in the pre-serialized body.
  #   * The signing secret is the ONLY PII the worker handles — and it handles it ONLY in
  #     memory, never logging it.
  #
  # ## Job args shape
  #
  # The job args are opaque-ID/token/enum/number — the F2.1 token-only-args convention:
  #
  #     %{
  #       "endpoint_id"      => "uuid-of-webhook-row",    # opaque ID
  #       "idempotency_key"  => "uuid-per-event",          # opaque ID
  #       "event_type"       => "invoice.created",         # enum / bounded string
  #       "body"             => "{"event":"invoice.created",...}",  # pre-serialized JSON
  #       "org_id"           => "uuid-of-org"              # opaque ID (scoping)
  #     }
  #
  # The `body` field is an opaque pre-serialized JSON string — it carries the masked
  # payload but NOT the signing secret, NOT decrypted PII, and NOT any storage name.
  # This satisfies the token-only-args invariant: the args hold references and bounded
  # data, never plaintext PII values.
  #
  # ## SSRF / egress guard (issue #25)
  #
  # The endpoint URL is a TENANT-SUPPLIED value: an org admin registers it on the
  # `webhook🔒` Tier-0 config row. Before #25 the worker POSTed it verbatim through a
  # redirect-following adapter, so any tenant that could register an endpoint could make
  # the platform issue signed POSTs to `169.254.169.254` (cloud instance metadata),
  # loopback, or RFC1918 — and a redirect let a benign-looking public URL pivot inward.
  #
  # `perform/1` now runs `Samen.Egress.Guard.check/2` — the SAME guard the automation
  # `webhook` action uses — BEFORE `deliver/3`, and before the signing secret is even
  # revealed (a request we are going to refuse has no business decrypting a credential).
  # The guard is https-only outside `:dev`/`:test` and resolve-then-deny for
  # loopback/RFC1918/link-local/CGNAT and their IPv6 forms; an unresolvable host is
  # refused too.
  #
  # A blocked URL is a `{:discard, reason}`, NOT an `{:error, reason}`: it is a permanent
  # configuration fault, not a transient network one. Discarding means the job is never
  # POSTed and never retried — 20 attempts against the metadata service would be the same
  # defect twenty times over. The reason string names the endpoint and the guard verdict so
  # the DLQ read (`state = 'discarded'`) says why.
  #
  # Redirects are off in `Samen.Webhook.HttpAdapter.Httpc` as of #25, so a 3xx is a
  # delivery failure rather than a followed hop.
  #
  # ## HTTP adapter injection
  #
  # The HTTP client is injected via `:http_adapter` in job args (for tests) or via
  # `Application.get_env(:samen_core, :webhook_http_adapter)`. The default is
  # `Samen.Webhook.HttpAdapter.Httpc` (uses Erlang's built-in `httpc`).

  use Oban.Worker,
    queue: :webhooks_out,
    max_attempts: 20,
    unique: [fields: [:args], keys: [:idempotency_key], period: 86_400]

  alias Samen.Webhook.Signer

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    endpoint_id = Map.fetch!(args, "endpoint_id")
    body = Map.fetch!(args, "body")
    repo = resolve_repo(args)

    with {:ok, endpoint} <- load_endpoint(endpoint_id, repo),
         {:ok, url} <- endpoint_url(endpoint),
         :ok <- egress_check(url),
         {:ok, secret} <- reveal_secret(endpoint, endpoint_id, repo),
         {:ok, _} <- deliver(url, body, secret) do
      :ok
    else
      {:error, :shredded} ->
        # The endpoint's org has been shredded — the secret is gone. Discard.
        {:discard, "signing secret shredded (org erasure)"}

      {:error, :key_lost} ->
        # The key of the secret was recorded lost: it can never be read, and no retry changes that. Discard.
        {:discard, "signing secret key recorded lost"}

      {:error, :not_found} ->
        # Endpoint row deleted between enqueue and delivery. Discard.
        {:discard, "webhook endpoint not found: #{endpoint_id}"}

      {:error, {:egress_blocked, reason}} ->
        # Issue #25: the registered URL failed the SSRF/egress guard. PERMANENT —
        # never POSTed, never retried. Fail closed and say why.
        {:discard,
         "webhook endpoint URL refused by egress guard (#{reason}): endpoint #{endpoint_id}"}

      {:error, reason} when reason in [:subject_mismatch, :field_mismatch] ->
        # The signing secret is a token minted for another subject or field. A binding mismatch is
        # PERMANENT (no retry can fix the row), so discard and report ONCE, value- and token-free,
        # naming the endpoint so an operator can find the row.
        Samen.Observability.Failure.report_write(
          :vault_token_unbound,
          %{org_id: Map.get(args, "org_id")},
          reason
        )

        {:discard, "webhook signing secret not bound to endpoint #{endpoint_id} (#{reason})"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Private

  defp load_endpoint(id, repo) when is_binary(id) and not is_nil(repo) do
    case repo.get_by(oban_webhook_endpoint_table(), [id: id]) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  rescue
    e ->
      # A lookup that FAILED (an outage, an unwired endpoint module) is not "the endpoint was deleted": answering
      # :not_found made `perform/1` DISCARD the delivery for good. It is a transient, reported error, so Oban retries.
      Samen.Observability.Failure.report(:webhook_delivery_load_endpoint, nil, e)
      {:error, :endpoint_unavailable}
  end

  defp load_endpoint(_id, nil) do
    # No repo configured — fail closed.
    {:error, :no_repo}
  end

  # Try to use the configured vault + repo to reveal the signing secret. The reveal asserts the
  # endpoint's own id as the vault subject (a signing secret is minted under the endpoint's
  # primary key): a row whose `signing_secret` holds another subject's token is refused as
  # `{:error, :subject_mismatch}` before any key is unwrapped, never signed with (`perform/1` discards
  # it: a mismatch is permanent).
  defp reveal_secret(endpoint, endpoint_id, repo) do
    vault = Application.get_env(:samen_core, :vault_module, Samen.Vault)

    case Map.get(endpoint, :signing_secret) do
      %Samen.Masked{} = masked ->
        vault.reveal(masked, repo, subject_id: endpoint_id, field: {:pii_secret, :signing_secret})

      nil ->
        {:error, :no_secret}

      secret when is_binary(secret) ->
        # Already plaintext (e.g. in-memory test stub).
        {:ok, secret}
    end
  end

  defp endpoint_url(endpoint) do
    case Map.get(endpoint, :url) do
      nil -> {:error, :no_url}
      url -> {:ok, url}
    end
  end

  # Issue #25 / T161 §5.3 — the delivery-time SSRF authority. Wrapped in
  # `{:egress_blocked, reason}` so `perform/1`'s `else` can tell a guard refusal (a
  # permanent discard) apart from a transient delivery error (an Oban retry), and so no
  # other `{:error, atom}` in the `with` can be mistaken for one.
  defp egress_check(url) do
    case Samen.Egress.Guard.check(url) do
      :ok -> :ok
      {:error, reason} -> {:error, {:egress_blocked, reason}}
    end
  end

  defp deliver(url, body, secret) do
    timestamp = System.os_time(:second)
    signature = Signer.sign(body, timestamp, secret)

    adapter = delivery_adapter()
    adapter.post(url, body, [
      {"Content-Type", "application/json"},
      {"Samen-Signature", signature}
    ])
  end

  defp delivery_adapter do
    Application.get_env(:samen_core, :webhook_http_adapter, Samen.Webhook.HttpAdapter.Httpc)
  end

  defp resolve_repo(args) do
    case Map.get(args, "repo") do
      nil -> Samen.Repo.configured([:webhook_repo, :verify_repo])
      repo_str when is_binary(repo_str) ->
        String.to_existing_atom("Elixir.#{repo_str}")
    end
  rescue
    e ->
      # an unresolvable repo is `:no_repo` (a retried error, never a delivery); on record by name
      Samen.Observability.Failure.report(:webhook_delivery_repo, nil, e)
      nil
  end

  # Hook for the host app — returns the table module for webhook endpoint rows.
  # Overridden via `:webhook_endpoint_module` in app config.
  defp oban_webhook_endpoint_table do
    Application.get_env(:samen_core, :webhook_endpoint_module, __MODULE__)
  end
end
