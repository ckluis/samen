defmodule Samen.Reveal.Context do
  @moduledoc """
  The context a `Samen.Reveal.Grant` implementation decides on: who is asking
  (`actor`), for whose data (`subject_id`), on which `resource`/`action`, and the
  masked field's `label`. T1.6's grant model keys its distinct-party / time-boxed
  lookup on these.
  """
  @enforce_keys [:actor, :resource, :action]
  defstruct [:actor, :subject_id, :resource, :action, :label]

  @type t :: %__MODULE__{
          actor: term(),
          subject_id: String.t() | nil,
          resource: module(),
          action: atom(),
          label: atom() | nil
        }
end

defmodule Samen.Reveal.Grant do
  @moduledoc """
  Behaviour for the reveal grant seam (T1.6 fills this).

  A single callback, `granted?/1`, decides whether the given
  `Samen.Reveal.Context` is authorized to reveal plaintext. Return `true` ONLY for
  an active, unexpired, distinct-party-approved grant (T1.6). Anything else must
  return `false` — the reveal runtime treats `false` as `{:error, :denied}` and
  never touches the vault decrypt path.

  The DEFAULT implementation is `Samen.Reveal.DenyAll` (returns `false` for
  everything). Configure the real model with:

      config :samen_core, :reveal_grant, MyApp.Reveal.Grant
  """
  @callback granted?(Samen.Reveal.Context.t()) :: boolean()

  @doc """
  OPTIONAL batch form (ADR-052 §2.4.1): the verdict for each context, in order — exactly what
  `granted?/1` would answer for each, read in a bounded number of queries instead of one per
  context. `Samen.Api.PiiResolution.prefetch/4` calls it once per resolve call when the
  checker implements it, and falls back to `granted?/1` per context otherwise.
  """
  @callback granted_many([Samen.Reveal.Context.t()]) :: [boolean()]

  @optional_callbacks granted_many: 1
end

defmodule Samen.Reveal.DenyAll do
  @moduledoc """
  Default `Samen.Reveal.Grant` implementation: **deny everything**.

  This is the fail-closed seam T1.6 replaces. With no grant model configured,
  every `:reveal` denies — plaintext is never produced without an explicit,
  approving grant. A test or host that needs a reveal to succeed must configure an
  approving checker; the kernel ships denying.
  """
  @behaviour Samen.Reveal.Grant

  @impl true
  def granted?(_context), do: false
end

defmodule Samen.Reveal do
  @moduledoc """
  The `:reveal` runtime seam (T1.5 clause (c)): return vault plaintext for a
  **granted** actor, and **deny by default** otherwise.

  A reveal action is a first-class, introspectable marker on an Ash action
  (`reveal :action` in the `pii do` block; see `Samen.Pii.RevealAction` /
  `Samen.Pii.Info.reveal_action?/2`). This module is what such an action calls to
  actually produce plaintext. It enforces two gates in order:

    1. **Marker gate** — the action must be a declared reveal action for the
       resource. A non-reveal action can never produce plaintext through here.
    2. **Grant gate** — a `Samen.Reveal.Grant` implementation must approve the
       (actor, subject, resource, action) tuple. Without an approving grant, this
       denies with `{:error, :denied}` and NEVER touches the vault decrypt path.

  Only after BOTH gates pass does it call the single vault chokepoint
  (`Samen.Vault.reveal/3`). Plaintext is therefore produced by exactly one code
  path, guarded by the grant model.

  ## The grant seam T1.6 fills (default deny)

  `Samen.Reveal.Grant` is a behaviour with a single callback,
  `granted?(context) :: boolean`. The DEFAULT implementation is
  `Samen.Reveal.DenyAll`, which returns `false` for everything — so with no grant
  model wired, every ungranted `:reveal` denies (fail closed). T1.6 ships the real
  `RevealRequest` → distinct-party-approval → time-boxed grant model and configures
  it here:

      config :samen_core, :reveal_grant, MyApp.Reveal.Grant

  Until then, `Samen.Reveal.reveal/5` denies unless a test/host explicitly
  configures an approving grant checker. This is the policy seam, not a policy.
  """

  require Samen.Tracer

  alias Samen.Masked
  alias Samen.Pii.Info
  alias Samen.Reveal.Context

  @span_name "samen.reveal"

  @doc """
  Reveal the plaintext behind a `%Masked{}` value for `actor` performing
  `action_name` on `resource`.

  Denies (`{:error, :denied}`) unless BOTH:
    * `action_name` is a declared reveal action on `resource`
      (`Samen.Pii.Info.reveal_action?/2`), and
    * the configured `Samen.Reveal.Grant` implementation approves the context.

  Only then does it call `Samen.Vault.reveal/3` (the single decrypt chokepoint),
  which itself fails closed on shred / KMS outage. Returns:

    * `{:ok, plaintext}` — granted and decryptable
    * `{:error, :aggregate_actor_denied}` — the token-blind aggregate actor may
      NEVER reveal (T4.2 mutual exclusion; refused before any grant/vault check)
    * `{:error, :fleet_actor_denied}` — ADR-044 §4.6/§6.4/§16.2 (T82, carried-LOW 1):
      a fleet-credential actor (`Samen.Fleet.HeartbeatActor`) or the fleet-admin
      actor (`Samen.Fleet.AdminActor`) may NEVER reveal — refused STRUCTURALLY,
      before any grant/vault check, exactly like the aggregate actor above. Before
      this clause, a fleet actor was refused only by `Samen.Reveal.DenyAll`'s
      GRANT-level default deny (a live, permissively-configured grant checker would
      have let it through) — this is the fix carried-LOW 1 named: "add the
      structural `cond` clause refusing a fleet-credential actor in `Reveal`, and
      respecify/implement RP-J-6 to run with a PERMISSIVE grant checker so the
      structural refusal is what the test proves."
    * `{:error, :not_reveal_action}` — the action is not a declared reveal action
    * `{:error, :denied}` — no approving grant (default with DenyAll)
    * `{:error, :shredded | :unavailable | :not_found | term}` — from the vault

    * `{:error, :subject_required}` — no `:subject_id` was given (WP28 S2): refused after the
      structural gates and before the grant check, because the token is bound to its subject at
      the vault and the grant is scoped by it

  Required options:
    * `:repo` — the Ecto repo for the vault-row lookup (default: `config :samen_core, :vault_repo`; with neither,
      `{:error, :not_configured}`).
    * `:subject_id` — the subject (a non-empty string) the token was minted for: the grant is
      checked against it and the vault refuses a token bound to another subject. Also the reveal
      span's `subject_id` attribute.

  Optional:
    * `:field` — `{vault, field_name}`: the vault refuses a token minted for another field
      (`:field_mismatch`). Pass it whenever the caller knows the field.
    * `:grant_id` — the grant id, recorded as the reveal span's `grant_id` attribute.
    * `:reason` — a bounded reason CODE (an atom), recorded as the span's `reason`
      attribute. A binary (free text) is never put on the span.
    * `:vault` — the `Samen.Vault` module to call (defaults to `Samen.Vault`,
      injectable for tests).
    * `:grant` — override the configured grant checker (injectable for tests).
  """
  @spec reveal(term(), Masked.t(), atom(), module(), keyword()) ::
          {:ok, binary()}
          | {:error,
             :aggregate_actor_denied
             | :fleet_actor_denied
             | :not_reveal_action
             | :denied
             | :shredded
             | :unavailable
             | :not_found
             | :not_configured
             | term}
  def reveal(actor, %Masked{} = masked, action_name, resource, opts \\ []) do
    # ADR-052 §2.1 (R3): the WHOLE gate runs inside ONE reveal span, so a DENIED reveal is as
    # visible in the trace as a granted one. The span carries only the three allow-listed
    # attributes (`Samen.Tracer.with_reveal_span/3` strips anything else) and NEVER the
    # plaintext: the outcome rides the span STATUS as a bounded reason label.
    Samen.Tracer.with_reveal_span(@span_name, span_attrs(opts)) do
      result = gate(actor, masked, action_name, resource, opts)
      mark_outcome(result)
      result
    end
  end

  @doc "The name of the span every `reveal/5` call runs inside (ADR-052 §2.1)."
  @spec span_name() :: String.t()
  def span_name, do: @span_name

  # The allow-listed attributes, from the caller's opts. `reason` is accepted only as a
  # bounded ATOM code: a free-text reason belongs in the audited grant/aud_event row, not in
  # the trace sink.
  defp span_attrs(opts) do
    %{
      subject_id: opaque_id(Keyword.get(opts, :subject_id)),
      grant_id: opaque_id(Keyword.get(opts, :grant_id)),
      reason: reason_code(Keyword.get(opts, :reason))
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # ADR-052 §2.1.2 item 5: an id reaches the span only in an opaque-id SHAPE — a UUID string
  # (8-4-4-4-12 hex), a ULID string (26 Crockford base32), or an integer primary key passed as
  # an integer. A length cap alone let any short free string (a name, an email, a ticket note)
  # through; a digit STRING is refused too (a phone number has that shape). Anything else is
  # dropped, never trimmed or passed on.
  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @ulid ~r/\A[0-7][0-9A-HJKMNP-TV-Za-hjkmnp-tv-z]{25}\z/

  defp opaque_id(id) when is_binary(id) do
    if id =~ @uuid or id =~ @ulid, do: id, else: nil
  end

  defp opaque_id(id) when is_integer(id) and id >= 0, do: Integer.to_string(id)
  defp opaque_id(_), do: nil

  defp reason_code(code) when is_atom(code) and code not in [nil, true, false],
    do: Atom.to_string(code)

  defp reason_code(_), do: nil

  # A refusal is an ERROR status whose message is the bounded refusal atom (`denied`,
  # `not_reveal_action`, …) — never a value, never an inspected term.
  defp mark_outcome({:ok, _plaintext}), do: :ok

  defp mark_outcome({:error, reason}) do
    label = if is_atom(reason), do: Atom.to_string(reason), else: "error"
    ctx = :otel_tracer.current_span_ctx()
    :otel_span.set_status(ctx, :opentelemetry.status(:error, label))
    :ok
  end

  defp mark_outcome(_), do: :ok

  defp gate(actor, masked, action_name, resource, opts) do
    vault_mod = Keyword.get(opts, :vault, Samen.Vault)
    grant_mod = Keyword.get(opts, :grant, grant_checker())

    context = %Context{
      actor: actor,
      subject_id: Keyword.get(opts, :subject_id),
      resource: resource,
      action: action_name,
      label: masked.label
    }

    cond do
      # Mutual-exclusion gate (T4.2): the token-blind aggregate actor can NEVER
      # cross the reveal seam. The two operator paths — cross-tenant token-blind
      # aggregates and single-subject reveal — are MUTUALLY EXCLUSIVE by principal
      # class (doc §control "The two paths are mutually exclusive"). This is
      # structural: it precedes the grant check, so even a (spuriously present)
      # live grant cannot let an :operator_aggregate actor decrypt. There is no
      # code path by which the aggregate actor reaches the vault.
      Samen.Aggregate.Actor.aggregate?(actor) ->
        {:error, :aggregate_actor_denied}

      # ADR-044 §4.6/§6.4/§16.2 (T82, carried-LOW 1): a fleet-credential actor can
      # NEVER cross the reveal seam either — structural, precedes the grant check,
      # so even a (spuriously present) PERMISSIVE grant checker cannot let a fleet
      # actor decrypt. Mirrors the aggregate-actor clause immediately above; see
      # `Samen.Fleet.HeartbeatActor`/`Samen.Fleet.AdminActor` moduledocs.
      Samen.Fleet.HeartbeatActor.heartbeat_actor?(actor) or
          Samen.Fleet.AdminActor.admin_actor?(actor) ->
        {:error, :fleet_actor_denied}

      # Marker gate: only a declared reveal action can produce plaintext here.
      not Info.reveal_action?(resource, action_name) ->
        {:error, :not_reveal_action}

      # Subject gate (WP28 S2): a reveal is bound to the subject the token was minted for, so a
      # call without one is refused BEFORE the grant check (nothing to scope the grant by, and the
      # vault would apply no binding at all).
      not subject_given?(Keyword.get(opts, :subject_id)) ->
        {:error, :subject_required}

      # Grant gate: default-deny. No approving grant → deny, never decrypt.
      not grant_mod.granted?(context) ->
        {:error, :denied}

      true ->
        # Both gates passed → the single vault chokepoint.
        case vault_repo(opts) do
          {:ok, repo} ->
            # An integer key is the same subject as its decimal string (what the vault stored).
            vault_opts =
              opts |> Keyword.take([:subject_id, :field]) |> Keyword.update!(:subject_id, &to_string/1)

            vault_mod.reveal(masked, repo, vault_opts)

          :error ->
            {:error, :not_configured}
        end
    end
  end

  # `:repo` when the caller passes one, else the repo the app configured for the vault (`config :samen_core,
  # :vault_repo, MyApp.Repo`, which every generated app sets). Neither: `{:error, :not_configured}`, never a guess
  # and never a KeyError from inside the gate.
  defp vault_repo(opts) do
    case Keyword.get(opts, :repo) || Application.get_env(:samen_core, :vault_repo) do
      nil -> :error
      repo -> {:ok, repo}
    end
  end

  defp subject_given?(subject_id) when is_binary(subject_id), do: subject_id != ""
  defp subject_given?(subject_id) when is_integer(subject_id), do: true
  defp subject_given?(_), do: false

  @doc """
  The configured `Samen.Reveal.Grant` implementation. Defaults to
  `Samen.Reveal.DenyAll` (fail closed) until T1.6 wires the real grant model via
  `config :samen_core, :reveal_grant, MyApp.Reveal.Grant`.
  """
  @spec grant_checker() :: module()
  def grant_checker do
    Application.get_env(:samen_core, :reveal_grant, Samen.Reveal.DenyAll)
  end
end
