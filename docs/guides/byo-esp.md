# Bring-Your-Own ESP — wiring real email delivery without samen owning an adapter

**The boundary.** Samen does NOT ship a first-party email integration wired into every host by
default, and deliberately so (ADR-014, and the F1 decision to decline auto-wired first-party
adapters). Outbound email routes through a pluggable, **fail-honest** contract —
`Samen.Delivery.Provider` (ADR-038 §4 — the ADR-014 `Samen.Delivery.Adapter` contract, finalized
and renamed) — and the kernel ships:

| Adapter | Role | `deliver/2` when unconfigured |
|---|---|---|
| `Samen.Delivery.LocalSink` | dev/test | `{:ok, %{sink: true}}` — honest "captured, not delivered" |
| `Samen.Delivery.Smtp` | skeleton | `{:error, :not_configured}` — never a fake `{:ok, _}` |
| `Samen.Delivery.Api` (generic HTTP ESP) | skeleton | `{:error, :not_configured}` — never a fake `{:ok, _}` |

Additionally, first-party-but-separate real ESP adapter packages (`samen_postmark`, and
`samen_ses`/`samen_resend` following the same shape) ship as standalone mix projects (ADR-038
§8.1) implementing this SAME behaviour — pick one of those instead of BYO-ing your own if it fits.
A generated web app is wired for Postmark already: see "Postmark in production" below.

The load-bearing rule (Invariant D1, enforced by `Samen.Scopes.Marketing.SendWorker`): a send
reaches `:delivered` **if and only if** a *configured* adapter returned `{:ok, receipt}`. Your job
is to supply that configured adapter — in your HOST app, pulling whatever client library it needs
(or select one of the first-party packages above) — so samen never has to own a provider
dependency or a provider's failure modes.

This guide shows the two BYO shapes. `use Samen.Delivery.Provider` gives you overridable, honest
defaults for `capabilities/0` (`[]`), `verify_and_parse_event/3`/`parse_inbound/3`
(`{:error, :not_implemented}`), and `redact_payload/1` (identity) — so a minimal BYO adapter still
only implements TWO functions: `configured?/1` + `deliver/2`.

---

## The contract

```elixir
@callback configured?(config :: map()) :: boolean()
@callback deliver(message :: Samen.Delivery.Message.t(), config :: map()) ::
            {:ok, receipt :: map()} | {:error, reason :: term()}
```

- `configured?/1` — the gate. Return `true` ONLY when you have everything to actually dispatch
  (creds, endpoint). The SendWorker will NOT call `deliver/2` on an adapter that answers `false`;
  it treats it as fail-honest `:blocked` in non-test envs.
- `deliver/2` — return `{:ok, receipt}` ONLY when the message was actually dispatched. NEVER
  return `{:ok, _}` for a no-op — that is the exact lie the contract abolishes.

The `%Samen.Delivery.Message{}` you receive is **token-only**: the recipient is a vault reference,
not plaintext. Do not expect an address on the struct.

What the send carries arrives on the `config` map `deliver/2` is given: `Samen.Delivery.Chokepoint`
merges the content of THIS send (`:subject`, `:text_body`, `:html_body`, `:from`, `:headers`, `:action_link` and
`:resolve_recipient`) onto the provider config, whichever way the provider was selected. Call
`config.resolve_recipient.(message)` for the address: it answers `{:ok, address}` or `{:error, reason}`
(for the mail of sign-up, "account exists", password reset and invitations it is the framework's own
resolver, `Samen.Identity.MailRecipient`: the address registered, read from the account's first profile that lists it,
revealed through the vault at that moment; an account none of whose profiles lists it receives no auth mail and each
attempt leaves a warning for the operator, `{:error, :recipient_unresolved}`). Mail a person has
not been sent content for (a subject and a text body) must not be mailed with placeholder text:
`SamenPostmark.Provider` answers `{:error, :no_content}`.

**Marketing emails need headers.** They carry `List-Unsubscribe` and `List-Unsubscribe-Post`, so they leave only through an adapter that sends
`config[:headers]`, a list of `{name, value}`, and says so with `def capabilities, do: [:headers]`. `config[:from]` is the sender for this email: the
provider's own, or the one a template names and `Samen.Delivery.Senders` lists as verified for the organization.

---

## Option A — SMTP via `gen_smtp` (host-owned)

1. Add the client to YOUR host's deps (not samen's):

   ```elixir
   # driftwood/mix.exs
   {:gen_smtp, "~> 1.2"}
   ```

2. Implement the behaviour in your host, pulling `gen_smtp` here (samen stays web/SMTP-dep-free):

   ```elixir
   defmodule Driftwood.Delivery.GenSmtp do
     use Samen.Delivery.Provider

     @impl true
     def configured?(%{host: h, username: u, password: p})
         when is_binary(h) and is_binary(u) and is_binary(p) and h != "" and u != "" and p != "",
         do: true
     def configured?(_), do: false

     @impl true
     def deliver(%Samen.Delivery.Message{} = msg, config) do
       # Ask for the recipient (the framework resolver reveals it from the vault at this moment).
       case config.resolve_recipient.(msg) do
         {:ok, to} ->
           email = {config.username, [to], :binary.bin_to_list(render(config))}

           relay = [relay: config.host, username: config.username, password: config.password,
                    port: Map.get(config, :port, 587), tls: :always, auth: :always]

           # Return {:ok, receipt} ONLY on a real send.
           case :gen_smtp_client.send_blocking(email, relay) do
             receipt when is_binary(receipt) -> {:ok, %{smtp: true, receipt: receipt}}
             {:error, _type, reason} -> {:error, reason}
             {:error, reason} -> {:error, reason}
           end

         {:error, reason} ->
           {:error, reason}
       end
     end

     # your MIME assembly, built from config.subject, config.text_body and config.html_body
     defp render(_config), do: "..."
   end
   ```

3. Point the kernel at your adapter + creds via config (creds from the environment in
   `config/runtime.exs`, never committed):

   ```elixir
   config :samen_core, :delivery_provider,
     {Driftwood.Delivery.GenSmtp,
      %{
        host: System.get_env("SMTP_HOST"),
        username: System.get_env("SMTP_USER"),
        password: System.get_env("SMTP_PASS"),
        port: 587
      }}
   ```

## Option B — HTTP ESP (SendGrid / Postmark / SES)

Identical shape; the client is an HTTP lib (`Req`/`Finch`) in YOUR host:

```elixir
defmodule Driftwood.Delivery.Esp do
  use Samen.Delivery.Provider

  @impl true
  def configured?(%{api_key: k, endpoint: e})
      when is_binary(k) and is_binary(e) and k != "" and e != "", do: true
  def configured?(_), do: false

  @impl true
  def deliver(%Samen.Delivery.Message{} = msg, %{api_key: key, endpoint: endpoint} = config) do
    case config.resolve_recipient.(msg) do         # governed vault reveal, done by the framework
      {:ok, to} ->
        case Req.post(endpoint,
               auth: {:bearer, key},
               json: %{to: to, subject: config.subject, text: config.text_body, html: config[:html_body]}) do
          {:ok, %{status: s, body: body}} when s in 200..299 -> {:ok, %{esp: true, id: body["id"]}}
          {:ok, %{status: s}} -> {:error, {:esp_status, s}}
          {:error, _reason} -> {:error, :transport}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
```

```elixir
config :samen_core, :delivery_provider,
  {Driftwood.Delivery.Esp, %{api_key: System.get_env("ESP_API_KEY"), endpoint: System.get_env("ESP_ENDPOINT")}}
```

A host that wired a provider through the per-worker config instead
(`config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: ..., adapter_config: ...`, or the same
keys on `Samen.Scopes.Marketing.SendWorker`) keeps working: the content of a send is merged onto that
adapter's config exactly as it is onto `:delivery_provider`
(`samen_core/test/delivery/chokepoint_content_test.exs`, "an app that wired a provider through the per-worker config").
`:delivery_provider` wins when both are set; `:delivery_provider_overrides` (a map of org id to
`{module, config}`) overrides it for one organisation.

---

## Postmark in production

A generated web app depends on `samen_postmark`, and its `config/runtime.exs` accepts exactly one of two
mail states in production:

| State | Variables | What happens |
|---|---|---|
| Postmark | `POSTMARK_SERVER_TOKEN` (the Postmark server token: Servers, your server, API Tokens) and `MAIL_FROM` (the address mail is sent from; it needs a sender signature or a verified domain in Postmark), both set | the app mails the sign-up code and link, the "account exists" notice, the password-reset link and the invitation, as text and HTML, to the address the person registered with |
| No mail | `MAIL_PROVIDER=none` (exactly `none`), neither Postmark variable set | the app starts with no provider; every send answers `{:error, :adapter_unconfigured}`, and no sign-up, password-reset or invitation mail is sent (accounts are created by the operator); `config :samen_core, :mail_declared_none, true` is set and `mix samen.doctor` reports `mail: declared none` |

`PHX_HOST`, the public hostname, is a production requirement of every generated web app: it is the endpoint's URL and
the base of every link in the mail.
Anything else refuses the production start, with a sentence of its own naming the variables at fault and both ways
out: nothing set; only one of the two Postmark variables; `MAIL_PROVIDER=none` together with a Postmark variable; any
other `MAIL_PROVIDER` value (not printed). Values are trimmed; an empty or whitespace-only variable counts as unset. For
example, with only the token set:

    Acme mail is half set: POSTMARK_SERVER_TOKEN is set but MAIL_FROM is missing. Set POSTMARK_SERVER_TOKEN and MAIL_FROM to send mail through Postmark, or set MAIL_PROVIDER=none to start without mail (no sign-up, password-reset or invitation mail is then sent).

An app that already configures a provider itself (`:delivery_provider`, or the per-worker `adapter:` config) does not
add this block and keeps its provider. To use another provider in a generated app replace the Postmark tuple in
`config/runtime.exs` with that adapter's own module and config, for example the generic HTTP adapter above:

```elixir
config :samen_core, :delivery_provider,
  {Driftwood.Delivery.Esp, %{api_key: System.fetch_env!("ESP_API_KEY"), endpoint: System.fetch_env!("ESP_ENDPOINT")}}
```

`mix samen.doctor` names the provider (a Postmark app shows `SamenPostmark.Provider`), says
`mail: declared none` for the second state and `configured by the app (per-worker config)` for a provider wired
through the per-worker config.

Development and test keep the local sink (`Samen.Delivery.LocalSink`); `Samen.Delivery.ProdGuard` refuses
a production start that routes mail to it.

What is tested, and what is not:

- Tested without network: the recipient resolution (the registered address, never an edited profile
  email; one profile revealed at a time), the content the adapter sends (subject, text and HTML bodies;
  `{:error, :no_content}` without a subject or a text body), that the adapter's error answers are an allowlist and
  neither they nor the logs hold a recipient, token, code or body, that the answer to a reset, resend or sign-up does
  not wait for the provider, the generated `config/runtime.exs` of every web shape (every refusal, both accepted
  states), and on a generated app in production the seven refused mail states and the two accepted ones, the `none` state through the mailer, and a
  sign-up that reaches the adapter's transport (injected through the provider config) with the registered address, the
  subject, the code and the link (the flagship probe, `scripts/ci pr --only gen_flagship_probe`). The image of a
  `--deploy` app is built by the key store's container drill (`scripts/ci pr --only kms_container_drill`).
- Run against Postmark with its test token (`SAMEN_POSTMARK_SMOKE=1 mix samen.smoke.postmark`, in
  `samen_postmark`): the task sends the rendered verify mail through the delivery chokepoint from
  `sender@example.com` to `recipient@example.com`; the API accepted it and answered `Test job accepted`; nothing is
  delivered with that token. The task refuses to run where the app configures a delivery provider.
- Not tested: delivery to a real inbox. It needs your server token and a sender signature; send yourself a
  sign-up code after the first deploy.
- `samen_resend` and `samen_ses` send plain text, with placeholder text for a send that has no subject or text body;
  `samen_postmark` is the adapter for the mail above.
- The marketing send worker, the notification email worker, the send-email automation action, the chat escalation and
  the support reply handler hand the provider its configuration only. They mail through a provider once the app gives
  them content and a recipient resolver: `SamenPostmark.Provider` answers `{:error, :not_implemented}` when the config
  has no `:resolve_recipient`, and `{:error, :no_content}` when it has one but no subject and text body.

---

## Why samen does not own this

- **No provider lock-in / no provider dep in the kernel.** The behaviour references no HTTP/SMTP
  library; the client lives in your host, so samen's dependency surface (and its failure modes)
  stays provider-free.
- **The fail-honest boundary holds either way.** With no adapter configured, `configured?/1` is
  `false`, `deliver/2` returns `{:error, :not_configured}`, and the SendWorker blocks the send —
  a marketing "sent" never lies to a tenant. Wiring an adapter is purely additive.
- **PII stays governed.** The message is token-only; the recipient reveal is a governed vault read
  at the point of dispatch, so masking-by-construction is never bypassed to send an email.

## Verify

- [ ] `configured?/1` returns `false` with creds absent, `true` with them present.
- [ ] A send with your adapter configured reaches `:delivered` only on a real `{:ok, receipt}`.
- [ ] A send with creds removed is BLOCKED (not silently "delivered").
