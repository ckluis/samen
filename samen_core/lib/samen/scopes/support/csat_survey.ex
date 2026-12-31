defmodule Samen.Scopes.Support.CsatSurvey do
  @moduledoc """
  I6 (spec §I6, T79) — the governed CSAT survey request→response loop. Mirrors
  `Samen.Identity.Confirm`'s governed-module posture (ADR-035 §4.2 discipline,
  generalized): the backing `CsatSurveyToken` resource is default-deny
  (`policy always() do forbid_if(always()) end`); every real authorization
  decision for the anonymous survey-response flow lives HERE, in trusted
  Elixir code that calls Ash with `authorize?: false` — never a raw Ash policy
  bypass reachable from the public LiveView (the T78 KB-portal precedent used
  a genuine `bypass` policy for a READ; a single-use WRITE needs the atomic
  consume a trusted module controls — the same choice `Identity.AuthToken` /
  `Fleet.EnrollmentToken` already made).

  ## Why NOT `Samen.Auth.TokenConsume` verbatim

  `TokenConsume.consume_once/3` is hardcoded to `Identity.AuthToken`'s shape
  (a `context` enum column; a `[:id, :credential_id, :context, :consumed_at,
  :sent_to_bidx]` select list) — `CsatSurveyToken` has neither (survey tokens
  are single-purpose: one context, no bounded enum needed). `respond/4` below
  reimplements the SAME atomic discipline (`Ash.bulk_update!/4`, `strategy:
  [:atomic]`, a WHERE clause narrowed to `is_nil(consumed_at) and expires_at >
  now`) tailored to this resource's actual columns — same single-use
  guarantee under concurrency (two callers racing the same digest: only the
  FIRST to commit sees its row match; the second's WHERE no longer matches
  once the first's UPDATE commits), different shape. `Samen.Auth.TokenMint.
  digest/1` IS reused verbatim — it is genuinely generic (a pure SHA-256 hex
  digest, no resource coupling).

  ## Why dispatch is SYNCHRONOUS (mirrors `Samen.Delivery.AuthMailer`)

  Like an auth token, the CSAT survey link's raw value exists ONLY between
  mint and send — persisting it into a durable `oban_jobs` row (the
  `Samen.Delivery.Lifecycle.deliver/2` enqueue seam) would violate that
  invariant (a later retry could not reconstruct an already-minted,
  hashed-at-rest token). `send_survey/2` therefore mints + dispatches in the
  SAME call, reusing `Samen.Delivery.Lifecycle.EmailWorker`'s identical
  env/adapter resolution and the SAME `Samen.Delivery.Chokepoint` every other
  Delivery consumer routes through — fail-honest (Invariant D1: `sent_at` is
  set ⟺ the chokepoint genuinely returned `{:ok, _}`), suppression-checked
  automatically (`Chokepoint.send/2` step 3), never a faked `:sent`.
  """

  alias Samen.Auth.TokenMint
  alias Samen.Delivery.Chokepoint
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.Message
  alias Samen.Delivery.Rendering
  alias Samen.RowSecurity

  require Ash.Query
  require Logger

  @survey_ttl_seconds 30 * 24 * 60 * 60

  @type mods :: %{required(:csat_survey_token) => module(), required(:csat) => module()}

  @doc """
  Mint a fresh single-use survey token for `ticket` and dispatch it through the
  fail-honest Delivery chokepoint. Best-effort by contract (see
  `Samen.Scopes.Support.CsatSurveyDispatch` — call this only AFTER the
  triggering write already committed, e.g. from an `after_transaction` hook,
  never from inside its own transaction). NEVER raises.

  Returns:
    * `{:ok, :sent}`       — the token was minted AND the chokepoint genuinely
      dispatched (`sent_at` is set on the token row)
    * `{:ok, :blocked}`    — minted, but no delivery adapter is configured
      (honest, never faked to `:sent`)
    * `{:ok, :suppressed}` — minted, but the recipient is suppressed (the
      chokepoint refused BEFORE the adapter's `deliver/2` was ever called)
    * `{:error, reason}`   — the mint itself failed (no token row exists; no
      send was attempted)
  """
  @spec send_survey(mods(), struct(), keyword()) ::
          {:ok, :sent | :blocked | :suppressed} | {:error, term()}
  def send_survey(%{} = mods, ticket, opts \\ []) do
    RowSecurity.with_org(ticket.org_id, fn ->
      raw_token = mint_raw_token()

      expires_at =
        DateTime.utc_now()
        |> DateTime.add(@survey_ttl_seconds, :second)
        |> DateTime.truncate(:second)

      # Every CsatSurveyToken attribute is `public?: false` (same posture as
      # `Identity.AuthToken`) — a plain `for_create/3` attrs map is refused
      # (`NoSuchInput`, ADR-035 §4.2's own precedent: `Samen.Auth.TokenMint.
      # mint/5` sets AuthToken's private columns the SAME way). `org_id` is the
      # one exception (the `Samen.Resource` core attribute, always accepted).
      mods.csat_survey_token
      |> Ash.Changeset.for_create(:create, %{org_id: ticket.org_id}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:ticket_id, ticket.id)
      |> Ash.Changeset.force_change_attribute(:agent_id, Keyword.get(opts, :agent_id))
      |> Ash.Changeset.force_change_attribute(:token_digest, TokenMint.digest(raw_token))
      |> Ash.Changeset.force_change_attribute(:expires_at, expires_at)
      |> Ash.create(authorize?: false)
      |> case do
        {:ok, token_row} ->
          dispatch(mods, token_row, ticket, raw_token, opts)

        {:error, reason} ->
          Logger.warning(
            "[CsatSurvey] token mint FAILED ticket_id=#{inspect(Map.get(ticket, :id))}: " <>
              inspect(reason)
          )

          {:error, reason}
      end
    end)
  rescue
    e ->
      Logger.warning(
        "[CsatSurvey] send_survey RAISED (primary write unaffected): #{Exception.message(e)}"
      )

      {:error, e}
  end

  @doc """
  Non-mutating preview: is `raw_token` a genuine, PENDING (unconsumed,
  unexpired) survey token? `{:ok, %{token: token}}` or `{:error,
  :invalid_token}` — one generic outcome (expired / already-consumed / unknown
  token all collapse together; no distinguishing oracle, mirroring `Samen.
  Identity.Invite`/`Confirm`'s anti-replay-oracle posture). Never consumes the
  token — `respond/4` does that atomically. While Support is off for the organisation
  (`Samen.Suites`) no token is valid.
  """
  @spec preview(mods(), String.t()) :: {:ok, map()} | {:error, :invalid_token}
  def preview(%{} = mods, raw_token) when is_binary(raw_token) do
    with {:ok, token} <- open_link(mods, TokenMint.digest(raw_token)),
         true <- is_nil(token.consumed_at) and DateTime.after?(token.expires_at, DateTime.utc_now()) do
      {:ok, %{token: token}}
    else
      _none -> {:error, :invalid_token}
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:csat_survey_preview, nil, e)
      {:error, :invalid_token}
  end

  # The link's row while Support is in use for its organisation. Whether the link was used or is too old is not asked here: `preview/2`
  # looks at the row, and `respond/4` leaves it to the one UPDATE of `consume_once/2`, which two answers at once cannot both pass.
  defp open_link(mods, digest) do
    RowSecurity.across("the link says which ticket of which organization it is about", fn ->
      mods.csat_survey_token
      |> Ash.Query.filter(token_digest == ^digest)
      |> Ash.Query.ensure_selected([:id, :org_id, :ticket_id, :agent_id, :expires_at, :consumed_at])
      |> Ash.Query.limit(1)
      # authz-scope: pre-auth survey-token preview keyed on the token digest (at most one row: 32 random bytes, and the digest
      # index is UNIQUE in every host and in a generated app's first migration; `limit(1)` stays as a bound, not as the
      # guard against a collision);
      # the anonymous respondent HAS no actor — the unguessable token is the capability
      |> Ash.read!(authorize?: false)
      |> case do
        [token] -> if(in_use?(token), do: {:ok, token}, else: :off)
        [] -> :none
      end
    end)
  end

  @doc """
  Respond to a survey: ATOMICALLY consume `raw_token` (single-use — a
  replayed/expired/unknown token is refused, `{:error, :invalid_token}`, and
  NOTHING is written — the reuse red path) then create the `Csat` response row
  in the SAME governed call, `authorize?: false`, addressed by the
  TOKEN-DERIVED `ticket_id`/`agent_id`/`org_id` — never client-supplied.
  `score` must be `1..5` (bounded; `{:error, :invalid_score}` otherwise — the
  token is NOT consumed on this refusal, so a genuine retry with a valid score
  still works).

  ## Distinct reason for a POST-CONSUME write failure (never misattributed)

  The atomic burn-before-write is structurally required for single-use under
  concurrency (only the FIRST caller's `UPDATE` matches; a replay after a
  successful response can never re-match) — so the token is consumed BEFORE the
  `Csat` write. If that follow-on write then fails (a DB blip), the token is
  already spent, but the failure is `{:error, {:write_failed, reason}}` — a
  DISTINCT reason, NEVER the load-bearing `:invalid_token` (the token WAS valid).
  This keeps the honest signal separate: `:invalid_token` means "bad/replayed
  token", `{:write_failed, _}` means "valid token, the write itself failed" —
  feedback loss is surfaced honestly instead of masquerading as a stale link.
  """
  @spec respond(mods(), String.t(), integer(), String.t() | nil) ::
          {:ok, term()}
          | {:error, :invalid_token | :invalid_score | {:write_failed, term()} | term()}
  def respond(%{} = mods, raw_token, score, comments \\ nil)
      when is_binary(raw_token) and is_integer(score) do
    RowSecurity.across("the link says which ticket of which organization it is about", fn ->
      if score in 1..5 do
        # read first: while Support is off for the organisation the link is not used up, and works when it is on again
        digest = TokenMint.digest(raw_token)

        with {:ok, _token} <- open_link(mods, digest),
             {:ok, token_row} <- consume_once(mods.csat_survey_token, digest) do
          write_response(mods, token_row, score, comments)
        else
          _none -> {:error, :invalid_token}
        end
      else
        {:error, :invalid_score}
      end
    end)
  rescue
    # A raise here is a PRE-consume failure (digest/consume leg) — the token was
    # not burned, so the fail-closed `:invalid_token` is correct. A POST-consume
    # write failure never reaches this clause: `write_response/4` rescues its own
    # write and returns the DISTINCT `{:write_failed, _}` reason.
    e ->
      Samen.Observability.Failure.report(:csat_survey_respond, nil, e)
      {:error, :invalid_token}
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp in_use?(%resource{org_id: org_id}),
    do: Samen.Suites.on?(:support) or Samen.Suites.on_for?(:support, %{org_id: org_id}, AshPostgres.DataLayer.Info.repo(resource, :read))

  defp mint_raw_token, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

  defp dispatch(_mods, token_row, ticket, raw_token, opts) do
    message = %Message{
      send_id: Ash.UUID.generate(),
      org_id: ticket.org_id,
      to_subscriber_id: token_row.id,
      template_id: "csat_survey"
    }

    {subject, text_body, html_body} =
      Rendering.csat_survey_content(raw_token, Samen.Identity.Language.of_recipient(ticket.org_id), base_url: Keyword.get(opts, :base_url))

    case Chokepoint.send(message,
           fallback_adapter: EmailWorker.resolve_adapter(),
           fallback_config: EmailWorker.adapter_config() || %{},
           content: %{subject: subject, text_body: text_body, html_body: html_body},
           env: EmailWorker.env()
         ) do
      {:ok, _receipt} ->
        mark_sent(token_row)
        {:ok, :sent}

      {:error, :suppressed} ->
        Logger.warning(
          "[CsatSurvey] survey SUPPRESSED at the delivery chokepoint " <>
            "ticket_id=#{ticket.id}"
        )

        {:ok, :suppressed}

      {:error, :adapter_unconfigured} ->
        Logger.warning(
          "[CsatSurvey] OPERATOR ALERT: survey BLOCKED (adapter unconfigured) " <>
            "ticket_id=#{ticket.id}"
        )

        {:ok, :blocked}

      {:error, reason} ->
        Logger.warning(
          "[CsatSurvey] survey delivery FAILED ticket_id=#{ticket.id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp mark_sent(token_row) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    token_row
    |> Ash.Changeset.for_update(:mark_sent, %{sent_at: now}, authorize?: false)
    |> Ash.update(authorize?: false)
  rescue
    e ->
      Logger.warning(
        "[CsatSurvey] mark_sent RAISED (send already dispatched): #{Exception.message(e)}"
      )

      :ok
  end

  # The CsatSurveyToken-shaped sibling of `Samen.Auth.TokenConsume.
  # consume_once/3` — see moduledoc for why the shared helper doesn't fit this
  # resource's columns. Same discipline: ONE `Ash.bulk_update!/4` forced to
  # `strategy: [:atomic]` against a query already narrowed to `token_digest ==
  # ^digest and is_nil(consumed_at) and expires_at > ^now`, targeting the
  # `:consume` action — a single SQL `UPDATE ... WHERE ... RETURNING`
  # statement, never a read-then-write race window.
  defp consume_once(csat_survey_token_mod, digest) do
    now = DateTime.utc_now()

    result =
      csat_survey_token_mod
      |> Ash.Query.filter(token_digest == ^digest and is_nil(consumed_at) and expires_at > ^now)
      |> Ash.Query.ensure_selected([:id, :org_id, :ticket_id, :agent_id, :consumed_at])
      |> Ash.bulk_update!(:consume, %{consumed_at: now},
        authorize?: false,
        strategy: [:atomic],
        return_records?: true,
        return_errors?: true
      )

    case result do
      %Ash.BulkResult{status: :success, records: [row | _]} -> {:ok, row}
      _ -> :error
    end
  end

  # Post-consume write leg. The token is ALREADY spent by the atomic `consume_once`
  # (single-use held); a failure of THIS write — a `{:error, _}` return OR a raise
  # (DB blip) — is surfaced as the DISTINCT `{:write_failed, reason}`, never conflated
  # with `:invalid_token`. Its own rescue keeps the raise from bubbling to `respond/4`'s
  # outer `:invalid_token` rescue (which is for the PRE-consume leg only).
  defp write_response(mods, token_row, score, comments) do
    case create_csat(mods, token_row, score, comments) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  rescue
    e -> {:error, {:write_failed, Exception.message(e)}}
  end

  defp create_csat(mods, token_row, score, comments) do
    mods.csat
    |> Ash.Changeset.for_create(
      :create,
      %{
        org_id: token_row.org_id,
        ticket_id: token_row.ticket_id,
        agent_id: token_row.agent_id,
        score: score,
        comments: comments,
        channel: :email,
        responded_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create(authorize?: false)
  end
end
