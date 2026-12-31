defmodule Samen.Delivery.AuthMailer do
  @moduledoc """
  ADR-035 §5 A2/A3/A5 — dispatch auth-lifecycle token emails (`:email_verify`,
  `:password_reset`, `:invite`) through the SAME fail-honest Delivery
  chokepoint transactional lifecycle mail uses (`Samen.Delivery.Lifecycle.EmailWorker`),
  honoring its CURRENT `:blocked` state exactly (ADR-014 §3, Invariant D1):
  `:test` env with no configured adapter captures via `Samen.Delivery.LocalSink`
  (honest "captured, not delivered"); any other env with no configured adapter
  is honestly `:blocked` (an `{:error, _}`, NEVER faked to `:sent`) — real ESP
  wiring is the same Phase 2 operator TODO already documented on
  `Samen.Delivery.Smtp`/`Samen.Delivery.Api`.

  ## Why NOT `Samen.Delivery.Lifecycle.deliver/2` (the Oban-durable enqueue seam)

  An auth token's RAW value exists ONLY between mint and send (ADR-035 §4.2 —
  "never persisted, never logged"). `Lifecycle.deliver/2` persists its args to
  a durable `oban_jobs` row for async retry — carrying the raw token through
  that row would violate the "never persisted" invariant; carrying nothing
  would leave a later retry unable to reconstruct an already-minted,
  hashed-at-rest token (only its SHA-256 digest survives). This module
  therefore dispatches SYNCHRONOUSLY, in the SAME call that minted the token,
  reusing `EmailWorker`'s identical env/adapter-resolution + fail-honest
  `decide/3` branching directly (the SAME chokepoint, not a fork of it) — a
  host that has wired ONE delivery adapter gets auth mail through it for
  free, with the exact same `:blocked` semantics.

  The raw token is NEVER threaded into any PERSISTED struct here: the
  token-only `%Message{}` (what gets logged/persisted to a delivery record)
  stays token/PII-free. The raw token lives only on the caller's stack and in
  the transient, non-persisted delivery CONTENT this module renders through
  `Samen.Delivery.Rendering.auth_content/4` (subject + text/html body + the
  actionable `/verify|/reset|/invite` link, F1/T111) and hands to the chokepoint as
  the `:content` of this send — the SAME seam `Samen.Notifications.Digest` uses to
  carry rendered digest content: `LocalSink` captures it in test, a real adapter
  (the provider a host configures, an ESP adapter package in production) mails it. A caller that does not thread a
  `:raw_token` gets a bare send (no content) — never a crash.

  ## The recipient

  The content carries the resolver the adapter calls for the address:
  `Samen.Identity.MailRecipient.resolve/2`, over the identity modules the caller
  passes as `:mods`. The framework's resolver is the only one auth mail uses; a
  `:resolve_recipient` a host put in its provider config does not apply. A send whose
  address cannot be resolved is `{:error, :recipient_unresolved}`: nothing is sent.
  Every log line of this module names ids only.

  A mail whose send is running (or queued) in `dispatch_later/3` when the node stops is not sent: the person asks again.
  """

  require Logger

  alias Samen.Delivery.Chokepoint
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.Message
  alias Samen.Delivery.Rendering
  alias Samen.Identity.MailRecipient

  @contexts [:email_verify, :password_reset, :invite, :account_exists, :email_change, :email_change_notice, :email_changed_notice]

  @doc "The bounded set of auth-token email contexts this mailer accepts."
  @spec contexts() :: [atom()]
  def contexts, do: @contexts

  @doc """
  Dispatch an auth-token email AFTER the caller's answer is decided, off the caller's process.

  For the flows whose HTTP answer is uniform by design (password-reset request, resend of the confirmation, sign-up's
  verify mail and "account exists" notice): the answer must not wait on the mail provider and must not differ by
  whether the account exists. The send runs in a child of `Samen.Delivery.TaskSupervisor` (started by `samen_core`):
  fire and forget, the raw token and the code live only in that process's memory (never a job argument, never
  persisted). `on_sent` (an arity-0 function) runs in that process after a send that returned `{:ok, _}`. A send that
  returns an error, raises or exits is reported by name and failure kind only (`Samen.Observability.Failure`, the
  write `:auth_mail_dispatch`: no address, token, code or provider text) and reaches nobody.

  Returns `{:ok, :queued}` at once. With `config :samen_core, Samen.Delivery.AuthMailer, async: false` the send runs
  inline instead and the result is `dispatch/2`'s (a test host's switch, so a test reads what was sent right after its
  request).
  """
  @spec dispatch_later(atom(), keyword(), (-> any()) | nil) :: {:ok, term()} | {:error, term()}
  def dispatch_later(context, opts, on_sent \\ nil) when context in @contexts do
    later(
      fn -> run_detached(context, opts, on_sent) end,
      fn ->
        with {:ok, _receipt} = sent <- dispatch(context, opts) do
          if on_sent, do: on_sent.()
          sent
        end
      end
    )
  end

  @doc false
  # What an account that exists needs before its mail can be sent (the token row, the audit row), after the answer as well: a request that
  # wrote those rows first would take longer for an address that has an account. `prepare` answers `{:ok, opts, on_sent}` or `{:error, reason}`.
  @spec prepare_later(atom(), (-> {:ok, keyword(), (-> any()) | nil} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def prepare_later(context, prepare) when context in @contexts and is_function(prepare, 0) do
    later(fn -> prepare_detached(context, prepare) end, fn ->
      with {:ok, opts, on_sent} <- prepare.(), do: dispatch_later(context, opts, on_sent)
    end)
  end

  defp prepare_detached(context, prepare) do
    case prepare.() do
      {:ok, opts, on_sent} -> run_detached(context, opts, on_sent)
      {:error, reason} -> Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, reason_tag(reason))
    end
  rescue
    e -> Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, e)
  catch
    kind, _ -> Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, kind)
  end

  defp later(run, inline) do
    if async?() do
      # The request answers whatever happens here: a send that cannot be started (the supervisor is at its bound, or is
      # not running) is dropped and reported once, by its tag.
      started =
        try do
          Task.Supervisor.start_child(Samen.Delivery.TaskSupervisor, run)
        catch
          kind, _ -> {:error, kind}
        end

      case started do
        {:ok, _pid} -> :ok
        {:error, reason} -> Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, reason_tag(reason))
        _other -> Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, :unknown)
      end

      {:ok, :queued}
    else
      inline.()
    end
  end

  defp async?, do: Application.get_env(:samen_core, __MODULE__, [])[:async] != false

  @max_mail_tasks 200

  @doc "The most sends `dispatch_later/3` has in flight at once (the bound of `Samen.Delivery.TaskSupervisor`): 200."
  @spec max_mail_tasks() :: pos_integer()
  def max_mail_tasks, do: @max_mail_tasks

  defp run_detached(context, opts, on_sent) do
    case dispatch(context, opts) do
      {:ok, _receipt} -> if on_sent, do: on_sent.()
      {:error, reason} -> Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, reason_tag(reason))
    end
  rescue
    e ->
      warn_failed(context, opts, e.__struct__)
      Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, e)
  catch
    kind, _ ->
      warn_failed(context, opts, kind)
      Samen.Observability.Failure.report_write(:auth_mail_dispatch, nil, kind)
  end

  # The same ids-only warning a failed send leaves, for a send that raised or exited: the exception's module or the
  # exit's kind, never its message.
  defp warn_failed(context, opts, tag) do
    subscriber_id = Keyword.get(opts, :invitation_id) || Keyword.get(opts, :credential_id)

    Logger.warning(
      "[AuthMailer] auth token email FAILED in the send " <>
        "context=#{context} subscriber_id=#{subscriber_id} reason=#{tag |> inspect() |> String.trim_leading(":")}"
    )
  end

  @doc """
  Dispatch an auth-token email through the fail-honest chokepoint.

  `opts`:
    * `:org_id` — owning org UUID (nilable; a password-reset request is
      org-less at the Credential level, so `nil` is valid and expected there)
    * `:credential_id` — the Credential the token belongs to (REQUIRED for
      `:email_verify`/`:password_reset`/`:account_exists`; the `:account_exists` notice carries no token — it is
      the mail an address gets when someone signs up with it again, with a sign-in link and a reset link. `:email_change`
      goes to the new address the person asked for, `:email_change_notice`, without a token, to the current one, and `:email_changed_notice` to the one that was replaced)
    * `:invitation_id` — the `Identity.Invitation` the token belongs to
      (REQUIRED for `:invite` — an invite has no Credential yet; the
      recipient is resolved from the invitation row at real-send time, the
      SAME "reveal at send" discipline every other Delivery consumer uses)
    * `:raw_token` — the freshly-minted raw auth token. When present, this
      module renders real content (subject + text/html body + the actionable
      `/verify|/reset|/invite` link) via `Samen.Delivery.Rendering.auth_content/4`
      and threads it onto the send config. When absent, the send carries no
      rendered content (bare token-only envelope) — never a crash.
    * `:code` — for `:email_verify`, the six-digit confirmation code minted with the link; the mail leads with it
      (`Samen.Delivery.Rendering.auth_content/4`). It is rendered into the transient content only, like the token.
    * `:mods` — the identity modules the recipient is resolved through (`:credential`, `:user`, `:invitation`,
      `:repo`; see `Samen.Identity.MailRecipient`). Without them a provider that asks for the address gets
      `{:error, :recipient_unresolved}`.
    * `:to` — a function without arguments that answers `{:ok, address}`, for a mail to an address that is about to be
      replaced. It takes the place of the resolver and lives in the memory of the send, like the token.
    * `:base_url` — optional link prefix (falls back to
      `config :samen_core, Samen.Delivery.AuthMailer, base_url:`, then a
      site-relative path).

  The mail is in the language of the person who receives it (`Samen.Identity.MailRecipient.language/3`), whoever asked for it.

  Returns `{:ok, receipt}` (a `LocalSink` capture in `:test`, or a genuinely
  configured adapter's receipt) or `{:error, :adapter_unconfigured | reason}`
  — a blocked send is ALWAYS an `:error`, never a faked `:ok` (Invariant D1).
  """
  @spec dispatch(atom(), keyword()) :: {:ok, map()} | {:error, term()}
  def dispatch(context, opts) when context in @contexts do
    subscriber_id =
      case context do
        :invite -> Keyword.fetch!(opts, :invitation_id)
        _ -> Keyword.fetch!(opts, :credential_id)
      end

    message = %Message{
      send_id: Ecto.UUID.generate(),
      org_id: Keyword.get(opts, :org_id),
      to_subscriber_id: subscriber_id,
      template_id: to_string(context)
    }

    case Chokepoint.send(message,
           fallback_adapter: EmailWorker.resolve_adapter(),
           fallback_config: EmailWorker.adapter_config() || %{},
           content: content(context, opts),
           env: EmailWorker.env()
         ) do
      {:error, :adapter_unconfigured} = err ->
        Logger.warning(
          "[AuthMailer] OPERATOR ALERT: auth token email BLOCKED (adapter unconfigured) " <>
            "context=#{context} subscriber_id=#{subscriber_id}"
        )

        err

      {:error, :suppressed} = err ->
        Logger.warning(
          "[AuthMailer] auth token email SUPPRESSED at the delivery chokepoint " <>
            "context=#{context} subscriber_id=#{subscriber_id}"
        )

        err

      {:error, :recipient_unresolved} = err ->
        Logger.warning(
          "[AuthMailer] auth token email NOT SENT (no recipient address resolved) " <>
            "context=#{context} subscriber_id=#{subscriber_id}"
        )

        err

      {:error, reason} = err ->
        Logger.warning(
          "[AuthMailer] auth token email FAILED at the provider " <>
            "context=#{context} subscriber_id=#{subscriber_id} reason=#{reason_tag(reason)}"
        )

        err

      other ->
        other
    end
  end

  # Only the name of a failure is logged: an atom, or the leading atom of a tuple. A provider's reason can hold the
  # provider's own text (an address, a message), so the term itself is never written.
  defp reason_tag(reason) when is_atom(reason), do: reason
  defp reason_tag(reason) when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp reason_tag(_reason), do: :unknown

  # The rendered auth-email content is the `:content` of this send (subject, both bodies, the actionable link) plus the
  # framework's recipient resolver; the chokepoint merges it onto whichever provider config the send resolved. Built
  # with the content ONLY when a `:raw_token` is threaded through (a tokenless caller gets the resolver alone: a bare
  # envelope, no crash). The resolver replaces any a host put in its provider config.
  defp content(context, opts) do
    mods = Keyword.get(opts, :mods)
    to = Keyword.get(opts, :to)
    Map.put(rendered(context, opts), :resolve_recipient, fn %Message{} = m -> if to, do: to.(), else: MailRecipient.resolve(m, mods) end)
  end

  defp rendered(:account_exists, opts) do
    link_opts = [base_url: base_url(opts)]
    {subject, text_body, html_body} = Rendering.account_exists_content(language(:account_exists, opts), link_opts)
    {sign_in, _reset} = Rendering.account_exists_links(link_opts)

    %{subject: subject, text_body: text_body, html_body: html_body, action_link: sign_in}
  end

  defp rendered(:email_change_notice, opts) do
    link_opts = [base_url: base_url(opts)]
    {subject, text_body, html_body} = Rendering.email_change_notice_content(language(:email_change_notice, opts), link_opts)
    {_sign_in, reset} = Rendering.account_exists_links(link_opts)

    %{subject: subject, text_body: text_body, html_body: html_body, action_link: reset}
  end

  defp rendered(:email_changed_notice, opts) do
    {subject, text_body, html_body} = Rendering.email_changed_notice_content(language(:email_changed_notice, opts))
    %{subject: subject, text_body: text_body, html_body: html_body}
  end

  defp rendered(context, opts) do
    case Keyword.get(opts, :raw_token) do
      token when is_binary(token) ->
        link_opts = [base_url: base_url(opts)]
        {subject, text_body, html_body} = Rendering.auth_content(context, token, language(context, opts), [code: Keyword.get(opts, :code)] ++ link_opts)

        %{
          subject: subject,
          text_body: text_body,
          html_body: html_body,
          action_link: Rendering.auth_link(context, token, link_opts)
        }

      _ ->
        %{}
    end
  end

  defp language(context, opts), do: MailRecipient.language(context, Keyword.get(opts, :invitation_id) || Keyword.get(opts, :credential_id), Keyword.get(opts, :mods))

  defp base_url(opts) do
    Keyword.get(opts, :base_url) ||
      Application.get_env(:samen_core, __MODULE__, [])[:base_url] || ""
  end
end
