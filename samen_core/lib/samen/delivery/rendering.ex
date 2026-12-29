defmodule Samen.Delivery.Rendering do
  @moduledoc """
  PII-safe email rendering (C3, T29) — the vendor-generic CORE seam that turns a
  token-only `Samen.Delivery.Message` into a `Samen.Delivery.RenderedEmail` by
  resolving the recipient's address (and any vault-routed body fields) THROUGH
  `Samen.Api.PiiResolution` on the actor's plane. This is the INV-1 load-bearing
  render path: the recipient of an email legitimately needs plaintext (the mail is
  addressed TO them), so the **send plane resolves plaintext**; an operator
  previewing the same message holds no reveal grant, so the **operator plane
  masks** (`••••`).

  ## Why this lives in core (INV-4)

  Rendering is vendor-generic: it resolves fields through the single governed read
  path and interpolates them into a template. No ESP is special-cased and no vendor
  dep is pulled — the three first-party-but-separate adapter packages (ADR-038 §8)
  call `render_for_send/4` + `RenderedEmail.provider_payload/1` to obtain the
  minimal payload rather than hand-revealing/hand-masking inside `deliver/2`. Core
  stays green with every adapter absent.

  ## Never bypass PiiResolution, never hand-mask

  Every field that could be PII is resolved by `Samen.Api.PiiResolution.resolve/4`
  — the SAME seam every framework read surface (list/detail reads, CSV export
  cells, search projections, the notifications inbox) runs on. This module holds NO
  masking logic of its own; the plane decides, the resolver masks. On the send
  plane a vault-routed field resolves to plaintext (the recipient owns the mail);
  on an operator-preview plane it stays `%Samen.Masked{}` unless a reveal grant
  covers the subject.

  ## Composing the T28 send path

  `render_for_send/4` is what the `Samen.Delivery.Chokepoint` send path (and the
  ESP adapters it routes to) call to build the recipient-facing payload — see
  `Samen.Delivery.Chokepoint.render_for_send/4`, which delegates here.
  `preview_for_operator/4` renders the SAME message on the operator plane for an
  operator-facing preview surface, where it masks.

  ## The template

  `render/5` interpolates the resolved fields into a template function
  (`:template` opt; a sane vendor-generic default otherwise). Interpolating a
  resolved value uses `String.Chars`, so a `%Masked{}` renders `••••` in the body
  automatically — the mask is the field's normal value, not a special case here.
  A host/adapter supplies its real templates via the `:template` opt.
  """

  use Gettext, backend: Samen.Gettext

  alias Samen.Api.PiiResolution
  alias Samen.Delivery.{Message, RenderedEmail}
  alias Samen.Masked

  @default_address_field :emails
  @default_name_field :display_name

  @doc """
  Render `message`'s recipient-facing email on the **send/recipient plane** — the
  recipient legitimately receives their own plaintext address and body. Returns a
  `Samen.Delivery.RenderedEmail` whose vault-routed fields are resolved CLEAR.

  `recipient` is the loaded recipient record (the vault subject); `resource` is its
  Ash resource module. `opts` thread through to the resolver (`:repo` required for
  a real decrypt; `:vault`/`:grant` injectable for tests) plus the render knobs
  (`:address_field`, `:name_field`, `:template`, and `:language` and `:time_zone`, those of the recipient,
  `Samen.Identity.Reader.of_recipient/2`: the template runs in them, and without them in the app's defaults).
  """
  @spec render_for_send(Message.t(), struct(), module(), keyword()) :: RenderedEmail.t()
  def render_for_send(%Message{} = message, recipient, resource, opts \\ []) do
    render(message, recipient, resource, send_plane_actor(), opts)
  end

  @doc """
  Render the SAME `message` on the **operator-preview plane** — an impersonating
  operator holds no reveal grant, so every vault-routed field renders `%Masked{}`
  (`••••`). Use this for any operator-facing preview of a sent message. The result
  is un-sendable by construction: `RenderedEmail.provider_payload/1` refuses a
  masked payload (INV-1).
  """
  @spec preview_for_operator(Message.t(), struct(), module(), keyword()) :: RenderedEmail.t()
  def preview_for_operator(%Message{} = message, recipient, resource, opts \\ []) do
    render(message, recipient, resource, operator_plane_actor(), opts)
  end

  @doc """
  Render `message` on an explicit plane `actor` (a `%{plane: ...}` map, the same
  actor shape `Samen.Api.PiiResolution` reads). Resolves the recipient record's
  vault-routed fields on that plane and interpolates them into the template.
  Prefer `render_for_send/4` / `preview_for_operator/4`.
  """
  @spec render(Message.t(), struct(), module(), map(), keyword()) :: RenderedEmail.t()
  def render(%Message{} = message, recipient, resource, actor, opts) when is_map(actor) do
    address_field = Keyword.get(opts, :address_field, @default_address_field)
    name_field = Keyword.get(opts, :name_field, @default_name_field)
    template_fun = Keyword.get(opts, :template, &default_template/1)
    language = Keyword.get(opts, :language)

    [resolved] = PiiResolution.resolve([recipient], resource, actor, resolve_opts(opts))

    to = Map.get(resolved, address_field)
    name = Map.get(resolved, name_field)

    {subject, text_body, html_body} =
      Samen.Languages.with_language(language, fn ->
        Samen.TimeZones.with_zone(opts[:time_zone], fn -> template_fun.(%{to: to, name: name, template_ref: message.template_id}) end)
      end)

    %RenderedEmail{
      send_id: message.send_id,
      template_ref: message.template_id,
      to_subscriber_id: message.to_subscriber_id,
      to: to,
      subject: subject,
      text_body: text_body,
      html_body: html_body,
      provider_message_id: nil,
      vault_token_ref: token_ref(recipient, address_field)
    }
  end

  @doc """
  The vendor-generic default template. A host/adapter overrides it via the
  `:template` opt with its real subject/body. Interpolating `to` uses
  `String.Chars`, so a masked address renders `••••` in the body with no special
  casing.
  """
  @spec default_template(map()) :: {String.t(), String.t(), String.t()}
  def default_template(%{to: to, name: name}) do
    # a masked value fills in as `••••`, here as in any other text
    hello = dgettext("mail", "Hello %{name},", name: name)
    sent_to = dgettext("mail", "This message was sent to %{address}.", address: to)
    why = dgettext("mail", "You are receiving it because of activity on your account.")

    {dgettext("mail", "Your account update"), "#{hello}\n\n#{sent_to}\n#{why}\n", "<p>#{html_safe(hello)}</p><p>#{html_safe(sent_to)}</p><p>#{html_safe(why)}</p>"}
  end

  @doc """
  HTML-escape a recipient/tenant-derived value for safe interpolation into an
  email **HTML body**, via the framework's sanctioned `Phoenix.HTML.Safe`
  mechanism — the SAME protocol `%Samen.Masked{}` already implements
  (`Samen.Masked`'s `defimpl Phoenix.HTML.Safe`). Consequences, both load-bearing:

    * a **plaintext** value on the send plane has every HTML-meaningful character
      (`<`, `>`, `&`, `"`, `'`) entity-encoded, so a `display_name`/`org_name`
      like `O'Brien <script>…</script>` becomes inert text, never executable
      markup (F3 stored-XSS fix, T111);
    * a **`%Samen.Masked{}`** value on an operator-preview plane routes through
      the Masked impl and renders `••••` (never a `vt_` token, never
      double-escaped) — the masking discipline is preserved unchanged.

  Escaping belongs on HTML bodies ONLY. A **text body** is not HTML — escaping
  `<` there would corrupt a legitimate plain-text name — so text bodies keep
  plain `String.Chars` interpolation (which still renders `%Masked{}` as `••••`).
  """
  @spec html_safe(term()) :: String.t()
  def html_safe(value) do
    value
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  @doc """
  The HTML form of a plain-text body: the text escaped through `html_safe/1`, a blank line starting a new paragraph
  (`<p>`) and a single line break a `<br>`. Plain text is never handed to a provider as HTML.
  """
  @spec html_from_text(String.t()) :: String.t()
  def html_from_text(text) when is_binary(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.split(~r/\n{2,}/, trim: true)
    |> Enum.map_join(fn paragraph ->
      "<p>" <> (paragraph |> String.split("\n") |> Enum.map_join("<br>", &html_safe/1)) <> "</p>"
    end)
  end

  # The T110 route segment each auth context links to: `GET /verify/:token`,
  # `GET /reset/:token`, `GET /invite/:token`, `GET /email/:token` (the token legitimately rides IN
  # the URL path — that is how it arrives; a credential/password never does).
  @auth_link_segments %{email_verify: "verify", password_reset: "reset", invite: "invite", email_change: "email"}

  @doc """
  Build the recipient-facing CONTENT (subject + text body + html body) for an
  auth-lifecycle token email (`:email_verify` / `:password_reset` / `:invite`),
  carrying the actionable link to the correct T110 route (`/verify/:token`,
  `/reset/:token`, `/invite/:token`) (F1, T111).

  An `:email_verify` mail may carry a six-digit confirmation code (`:code`): the code comes first, in plain text,
  with how long it is valid, and the link below it is the other way to confirm. The subject never contains it.

  The raw token rides IN the URL path (that is how it arrives at the browser
  route — the objection is a credential/password appearing in a URL, never a
  bearer token that IS the URL's subject). The link is escaped through
  `html_safe/1` for the HTML body's `href`; the text body carries the bare URL.
  `:base_url` (opt, or `config :samen_core, Samen.Delivery.AuthMailer, base_url:`)
  prefixes the link; absent, the link is a site-relative path (`/verify/<token>`).

  `language` is the language of the person who receives the mail (`Samen.Identity.Language`): it is required, so that no mail is worded in
  the language of whoever happened to cause it.

  Returns `{subject, text_body, html_body}` — the SAME shape every
  `Samen.Delivery.Rendering` template function returns, so it threads through the
  send path identically.
  """
  @spec auth_content(atom(), String.t(), Samen.Languages.language(), keyword()) :: {String.t(), String.t(), String.t()}
  def auth_content(context, raw_token, language, opts \\ [])
      when is_map_key(@auth_link_segments, context) and is_binary(raw_token) and is_binary(language),
      do: Samen.Languages.with_language(language, fn -> auth_mail(context, auth_link(context, raw_token, opts), auth_code(opts)) end)

  defp auth_mail(context, link, code) do
    {subject, intro, cta} = auth_copy(context)

    text_body =
      code_text(code, intro) <>
        cta <>
        ":\n" <>
        link <>
        "\n\n" <>
        dgettext("mail", "If you did not request this, you can safely ignore this email.") <>
        "\n"

    html_body =
      code_html(code, intro) <>
        "<p><a href=\"#{html_safe(link)}\">#{html_safe(cta)}</a></p>" <>
        "<p>#{html_safe(dgettext("mail", "If the button above does not work, copy and paste this link into your browser:"))}<br>#{html_safe(link)}</p>" <>
        "<p>#{html_safe(dgettext("mail", "If you did not request this, you can safely ignore this email."))}</p>"

    {subject, text_body, html_body}
  end

  @doc """
  The actionable link `auth_content/4` puts in the email for `context` and `raw_token` (`/verify/:token`,
  `/reset/:token`, `/invite/:token`), prefixed by `:base_url` like the content's own link.
  """
  @spec auth_link(atom(), String.t(), keyword()) :: String.t()
  def auth_link(context, raw_token, opts \\ [])
      when is_map_key(@auth_link_segments, context) and is_binary(raw_token) do
    base_url = opts |> Keyword.get(:base_url) |> normalize_base_url()
    "#{base_url}/#{Map.fetch!(@auth_link_segments, context)}/#{raw_token}"
  end

  @doc """
  The notice sent to an address that tries to sign up when an account already exists for it: `{subject, text_body,
  html_body}`, in the receiver's `language`, with a sign-in link and a password-reset link and no token. `:base_url` prefixes the links; `:sign_in_path`
  and `:reset_path` default to `/login` and `/reset`.
  """
  @spec account_exists_content(Samen.Languages.language(), keyword()) :: {String.t(), String.t(), String.t()}
  def account_exists_content(language, opts \\ []) when is_binary(language),
    do: Samen.Languages.with_language(language, fn -> account_exists_mail(account_exists_links(opts)) end)

  defp account_exists_mail({sign_in, reset}) do
    intro = dgettext("mail", "Someone tried to create an account with this email address, and an account already exists for it.")
    ignore = dgettext("mail", "If this was not you, you can safely ignore this email.")

    text_body =
      Enum.join(
        [
          intro,
          dgettext("mail", "Sign in:") <> "\n" <> sign_in,
          dgettext("mail", "Forgot your password? Reset it:") <> "\n" <> reset,
          ignore <> "\n"
        ],
        "\n\n"
      )

    html_body =
      "<p>#{html_safe(intro)}</p>" <>
        "<p><a href=\"#{html_safe(sign_in)}\">#{html_safe(dgettext("mail", "Sign in"))}</a></p>" <>
        "<p>#{html_safe(dgettext("mail", "Forgot your password?"))} <a href=\"#{html_safe(reset)}\">#{html_safe(dgettext("mail", "Reset it"))}</a>.</p>" <>
        "<p>#{html_safe(ignore)}</p>"

    {dgettext("mail", "You already have an account"), text_body, html_body}
  end

  @doc """
  The notice the current address gets when its person asks to sign in with another one: `{subject, text_body, html_body}`, in the receiver's `language`.
  It has a password-reset link, for somebody who did not ask, and names no address.
  """
  @spec email_change_notice_content(Samen.Languages.language(), keyword()) :: {String.t(), String.t(), String.t()}
  def email_change_notice_content(language, opts \\ []) when is_binary(language) do
    {_sign_in, reset} = account_exists_links(opts)

    Samen.Languages.with_language(language, fn ->
      intro = dgettext("mail", "Someone who is signed in to your account asked to sign in with another email address. It changes when the other address is confirmed.")
      ours = dgettext("mail", "If this was you, there is nothing to do.")
      stop = dgettext("mail", "If this was not you, reset your password now. That stops the change and signs everybody out:")

      {dgettext("mail", "Your sign-in address is about to change"), Enum.join([intro, ours, stop <> "\n" <> reset <> "\n"], "\n\n"),
       "<p>#{html_safe(intro)}</p><p>#{html_safe(ours)}</p><p>#{html_safe(stop)}<br><a href=\"#{html_safe(reset)}\">#{html_safe(dgettext("mail", "Reset your password"))}</a></p>"}
    end)
  end

  @doc """
  The notice an address gets when its account signs in with another one from now on: `{subject, text_body, html_body}`, in the receiver's `language`. It names
  no address and has no link: this address opens nothing any more.
  """
  @spec email_changed_notice_content(Samen.Languages.language()) :: {String.t(), String.t(), String.t()}
  def email_changed_notice_content(language) when is_binary(language) do
    Samen.Languages.with_language(language, fn ->
      intro = dgettext("mail", "The address you sign in with was changed. This one no longer opens your account.")
      ours = dgettext("mail", "If this was you, there is nothing to do.")
      stop = dgettext("mail", "If this was not you, contact support now.")

      {dgettext("mail", "Your sign-in address was changed"), Enum.join([intro, ours, stop <> "\n"], "\n\n"), "<p>#{html_safe(intro)}</p><p>#{html_safe(ours)}</p><p>#{html_safe(stop)}</p>"}
    end)
  end

  @doc "The sign-in link of `account_exists_content/2` (the notice's action link) and its reset link."
  @spec account_exists_links(keyword()) :: {String.t(), String.t()}
  def account_exists_links(opts \\ []) do
    base_url = opts |> Keyword.get(:base_url) |> normalize_base_url()

    {"#{base_url}#{Keyword.get(opts, :sign_in_path, "/login")}",
     "#{base_url}#{Keyword.get(opts, :reset_path, "/reset")}"}
  end

  # The six digits a confirmation mail leads with (a `:code` option holding exactly six digits; anything else is no
  # code and the mail is the link-only mail).
  defp auth_code(opts) do
    case Keyword.get(opts, :code) do
      code when is_binary(code) -> if Regex.match?(~r/\A[0-9]{6}\z/, code), do: code
      _ -> nil
    end
  end

  defp code_text(nil, intro), do: intro <> "\n\n"

  defp code_text(code, intro) do
    Enum.join(
      [
        dgettext("mail", "Your confirmation code is %{code}", code: code),
        code_validity(),
        intro,
        dgettext("mail", "You can also confirm with the link below, on any device."),
        ""
      ],
      "\n\n"
    )
  end

  defp code_html(nil, intro), do: "<p>#{html_safe(intro)}</p>"

  # The code is digits (`auth_code/1`), so it can be put in bold in the escaped sentence.
  defp code_html(code, intro) do
    sentence = html_safe(dgettext("mail", "Your confirmation code is %{code}", code: code))

    "<p>#{String.replace(sentence, code, "<strong>#{code}</strong>")}</p>" <>
      "<p>#{html_safe(code_validity())}</p><p>#{html_safe(intro)} #{html_safe(dgettext("mail", "You can also confirm with the link below, on any device."))}</p>"
  end

  defp code_validity do
    minutes = div(Samen.Identity.Confirm.code_ttl_seconds(), 60)
    dngettext("mail", "The code is valid for %{count} minute.", "The code is valid for %{count} minutes.", minutes)
  end

  defp auth_copy(:email_verify),
    do:
      {dgettext("mail", "Verify your email address"), dgettext("mail", "Confirm your email address to finish setting up your account."),
       dgettext("mail", "Verify email address")}

  defp auth_copy(:password_reset),
    do: {dgettext("mail", "Reset your password"), dgettext("mail", "We received a request to reset your password."), dgettext("mail", "Reset your password")}

  defp auth_copy(:email_change),
    do:
      {dgettext("mail", "Confirm your new sign-in address"),
       dgettext("mail", "You asked to sign in with this email address from now on. Open the link within 24 hours to confirm it."), dgettext("mail", "Confirm this address")}

  defp auth_copy(:invite),
    do:
      {dgettext("mail", "You've been invited to join a team"),
       dgettext("mail", "You've been invited to join a team. Accept the invitation to get started."), dgettext("mail", "Accept invitation")}

  # The bounded lifecycle-event enum this module can render CONTENT for — the SAME
  # set `Samen.Delivery.Lifecycle.EmailWorker.events/0` dispatches. Kept here so the
  # per-EVENT copy lives with the other framework email templates (T151).
  @lifecycle_events ~w(welcome onboarding trial_ending payment_failed payment_recovered subscription_cancelled)

  @doc "The bounded set of lifecycle events `lifecycle_content/2` renders copy for."
  @spec lifecycle_events() :: [String.t()]
  def lifecycle_events, do: @lifecycle_events

  @doc """
  Build the recipient-facing CONTENT (subject + text body + html body) for a
  transactional **lifecycle** email — one of the six bounded events (T151). This is
  the lifecycle sibling of `auth_content/4`: `Samen.Delivery.Lifecycle.EmailWorker`
  merges it onto the send config so each of the six events reaches the ESP with its
  OWN distinct, appropriate subject+body — NOT the single static `adapter_config()`
  map that made every event (and, before a host set `:subject`, the literal
  `(rendering pending …)` placeholder) identical.

  The copy is generic framework transactional copy — it carries NO recipient PII
  (the recipient address is resolved downstream at `deliver/2` time via the vault
  reveal path, the token-only convention `EmailWorker` already follows), so unlike
  `render_for_send/4` there is no vault field to resolve here. That is why the
  token-only lifecycle/auth workers use this static-content seam rather than the
  recipient-loading `render_for_send/4` path `Samen.Notifications.Digest` uses.

  `language` is the language of who receives it, required as in `auth_content/4`.

  Returns `{subject, text_body, html_body}` — the SAME shape every
  `Samen.Delivery.Rendering` template function returns, so it threads through the
  send path identically.
  """
  @spec lifecycle_content(String.t() | atom(), Samen.Languages.language()) :: {String.t(), String.t(), String.t()}
  def lifecycle_content(event, language) when is_atom(event) and not is_nil(event),
    do: lifecycle_content(Atom.to_string(event), language)

  def lifecycle_content(event, language) when is_binary(event) and event in @lifecycle_events and is_binary(language),
    do: Samen.Languages.with_language(language, fn -> lifecycle_mail(event) end)

  defp lifecycle_mail(event) do
    {subject, intro, detail} = lifecycle_copy(event)

    text_body = intro <> "\n\n" <> detail <> "\n"

    html_body = "<p>#{html_safe(intro)}</p><p>#{html_safe(detail)}</p>"

    {subject, text_body, html_body}
  end

  defp lifecycle_copy("welcome"),
    do:
      {dgettext("mail", "Welcome to your new account"), dgettext("mail", "Welcome — your account is ready to use."),
       dgettext("mail", "You can sign in any time to get started. We're glad to have you on board.")}

  defp lifecycle_copy("onboarding"),
    do:
      {dgettext("mail", "Finish setting up your account"), dgettext("mail", "Let's finish getting your account set up."),
       dgettext("mail", "A few quick steps will help you get the most out of your account.")}

  defp lifecycle_copy("trial_ending"),
    do:
      {dgettext("mail", "Your trial is ending soon"), dgettext("mail", "Your free trial is ending soon."),
       dgettext("mail", "Add a payment method to keep your account active without interruption.")}

  defp lifecycle_copy("payment_failed"),
    do:
      {dgettext("mail", "Action needed: we couldn't process your payment"),
       dgettext("mail", "We were unable to process your most recent payment."),
       dgettext("mail", "Please update your payment details to avoid any interruption to your account.")}

  defp lifecycle_copy("payment_recovered"),
    do:
      {dgettext("mail", "Your payment went through"),
       dgettext("mail", "Good news — your most recent payment was processed successfully."),
       dgettext("mail", "Your account is fully active and no further action is needed.")}

  defp lifecycle_copy("subscription_cancelled"),
    do:
      {dgettext("mail", "Your subscription has been cancelled"), dgettext("mail", "Your subscription has been cancelled."),
       dgettext("mail", "You'll keep access until the end of your current billing period. We're sorry to see you go.")}

  # I6 (spec §I6, T79) — the CSAT survey link's route segment: `GET
  # /support/csat/:token` (`samen_module_routes :csat, Host.Support, repo:
  # ..., path: "/support/csat"`).
  @csat_survey_segment "support/csat"

  @doc """
  Build the recipient-facing CONTENT (subject + text body + html body) for a
  CSAT survey email (I6, T79) — the sibling of `auth_content/4` for the
  Support scope's single-use, tokenized survey-response link. The raw token
  rides IN the URL path exactly like `auth_content/4`'s `/verify/:token` (a
  bearer token that IS the URL's subject, never a credential/password) — the
  SAME sanctioned exception to "never put secrets in a URL" ADR-035 §4.2
  already established.

  Content carries NO recipient PII (generic framework copy, like
  `lifecycle_content/2`) — there is no vault field to resolve here (unlike
  `render_for_send/4`'s recipient-loading path); the Support scope has no
  modeled customer-contact resource to reveal from at all (a documented,
  honest substrate boundary — see `Samen.Scopes.Support.CsatSurvey`
  moduledoc). `:base_url` (opt, or `config :samen_core,
  Samen.Delivery.AuthMailer, base_url:`) prefixes the link; absent, the link
  is a site-relative path (`/support/csat/<token>`). `language` is that of the organization
  the survey comes from: the customer who receives it has no account.

  Returns `{subject, text_body, html_body}` — the SAME shape every
  `Samen.Delivery.Rendering` template function returns.
  """
  @spec csat_survey_content(String.t(), Samen.Languages.language(), keyword()) :: {String.t(), String.t(), String.t()}
  def csat_survey_content(raw_token, language, opts \\ []) when is_binary(raw_token) and is_binary(language),
    do: Samen.Languages.with_language(language, fn -> csat_survey_mail(raw_token, opts) end)

  defp csat_survey_mail(raw_token, opts) do
    base_url = opts |> Keyword.get(:base_url) |> normalize_base_url()
    link = "#{base_url}/#{@csat_survey_segment}/#{raw_token}"

    subject = dgettext("mail", "How did we do?")
    intro = dgettext("mail", "Your support ticket was recently resolved. We'd love to hear how it went.")
    cta = dgettext("mail", "Rate your experience")
    once = dgettext("mail", "This link is single-use and expires in 30 days.")

    text_body =
      intro <>
        "\n\n" <>
        cta <>
        ":\n" <>
        link <>
        "\n\n" <>
        once <>
        "\n"

    html_body =
      "<p>#{html_safe(intro)}</p>" <>
        "<p><a href=\"#{html_safe(link)}\">#{html_safe(cta)}</a></p>" <>
        "<p>#{html_safe(dgettext("mail", "If the button above does not work, copy and paste this link into your browser:"))}<br>#{html_safe(link)}</p>" <>
        "<p>#{html_safe(once)}</p>"

    {subject, text_body, html_body}
  end

  defp normalize_base_url(nil), do: ""
  defp normalize_base_url(url) when is_binary(url), do: String.trim_trailing(url, "/")

  # Only the resolver-relevant opts flow to PiiResolution.resolve/4.
  defp resolve_opts(opts), do: Keyword.take(opts, [:repo, :vault, :grant])

  # The recipient's OWN vault token, captured for internal correlation only. It is
  # NEVER placed in the provider payload — the payload-minimality gate proves so.
  defp token_ref(recipient, field) do
    case Map.get(recipient, field) do
      %Masked{token: token} -> token
      _ -> nil
    end
  end

  # The canonical per-plane actor shapes (mirror `Samen.MaskingCase.plane_actor/1`
  # and the api_key auth resolver): the send/recipient plane is the tenant's own
  # plane (PII clear); the operator-preview plane is an impersonation session with
  # no reveal grant (PII masked).
  defp send_plane_actor, do: %{plane: :tenant}

  defp operator_plane_actor,
    do: %{plane: :operator, impersonation: %{session_id: "operator-preview"}}
end
