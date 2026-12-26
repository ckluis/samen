defmodule Samen.AI.Trace do
  @moduledoc """
  The model-call trace (plan O1; ADR-043 §3.2b, ADR-052 amendments): one
  `[:samen, :ai, :model_call]` telemetry span and one `samen.ai.model_call` OpenTelemetry span
  around every provider call `Samen.AI.Chokepoint` dispatches, `:complete` and `:embed` alike.

  ## What a trace holds

  An org id, code-constant keys, a pattern-checked model id, integers and closed-set values:

  | field | source |
  |---|---|
  | `call_id` | a fresh UUIDv7, the same on the event and the span |
  | `kind` | `:complete` or `:embed` |
  | `org_id` | the scope's org (a UUID), or `nil` for a system call |
  | `agent` | the agent definition's name, set by the agent loop from its own structure |
  | `provider` | the dispatched module's name, pattern-checked |
  | `model_requested`, `model` | ids matching `model_identifier?/1` (a plain identifier, a `/`-qualified path of at most four segments, an optional `@<8 digits>` or `@latest` pin), else `nil` |
  | `payload` | `Samen.AI.MaskedPayload.summary/1`: counts and bounded labels, never text |
  | `input_tokens`, `cached_input_tokens`, `output_tokens`, `duration` | integers |
  | `cache_write_input_tokens` | an integer, how many of the input tokens were written to the prompt cache; absent when the provider does not say |
  | `outcome`, `error_kind`, `simulated` | closed sets |

  NEVER prompt or completion text, an actor or user id, a vault token. Nothing here reads a
  sealed segment, an instruction, a turn or a tool, so a plaintext a grant legitimately
  admitted into a payload cannot reach the trace by any path. Token counts reveal a prompt's
  length, which ADR-043 §3.2b allows.

  ## The row

  Where the host mounts `Samen.AI.ModelCall` (`config :samen_core, :samen_ai_model_call_repo`),
  the call's row is written after the spans close, synchronously and best-effort, under the
  same call id. Unset, `store_configured?/0` is `false`, nothing queries, and nothing claims a
  row was stored.

  A trace write never touches a caller's open transaction. A call made inside a database
  transaction (the store repo's `in_transaction?/0` is true on this process) is traced by event
  and span and writes NO row; `[:samen, :ai, :model_call, :row_skipped]` (measurement `count: 1`,
  metadata `call_id`, `kind`, `reason: :in_transaction`) counts each one, so a missing row is
  never silent. (The Ecto sandbox is a transaction, so tests that assert a row run unsandboxed.)

  ## Retention

  Rows are bounded: `install_retention_specs/1` registers a `:delete` spec on `ai_model_call`'s
  `inserted_at` in the regular `:retention_specs` registry the daily `Samen.Retention.SweepWorker`
  sweeps, started from a transient `Samen.Observability` child wherever the store is configured.
  The window is `config :samen_core, Samen.AI.Trace, retention_days: n` (default
  30, an integer in 1..365; anything else raises at boot).

  ## It can never change a call's result

  `span/6` runs the dispatch exactly once and returns its result untouched. A call that raises, exits or throws is
  re-raised, exited or thrown unchanged; its `[:samen, :ai, :model_call, :exception]` event carries the start metadata
  plus `exception_kind` (`:error | :exit | :throw`), never the reason or the stacktrace (an exit reason can embed the
  request), and the OpenTelemetry span closes with a kind-only status, not a recorded exception. Everything the
  trace does around it (building the context, the events, the span) is guarded: an exception
  there is reported value-free (`Samen.Observability.Failure.report_write/3`) and the call
  carries on. The guard is around the TRACE, never around the provider call: an exception the
  call itself raises propagates exactly as it would untraced.

  ## The trace context

  `context/1` validates what the chokepoint is handed under `:trace`. `Samen.AI.complete/4` and
  `embed/3` set the org from the scope, never from a caller option, and ignore a `trace_agent:` option; the embeddings
  plane takes the scope's org too, for the vector it stores as well (only a call with no scope, a job re-embedding stored
  rows, uses its explicit `:org_id`, accepted only as a UUID); the agent loop sets `:agent` from the definition it is running (the definition's name, from the structure it
  built) on a private path, `Samen.AI.with_trace_agent/2`, and not as an option. The context never enters the sealed payload.
  """

  alias Samen.AI.{Completion, MaskedPayload}

  @event [:samen, :ai, :model_call]
  @row_skipped_event [:samen, :ai, :model_call, :row_skipped]

  # A bounded identifier: the shape a model id, an agent definition name and a provider module
  # name all share. Anything else is recorded as nil, never truncated or escaped.
  @identifier ~r/\A[A-Za-z0-9][A-Za-z0-9._:\-]{0,99}\z/

  @doc "Is `value` a bounded identifier (a model id, an agent name, a provider name)?"
  @spec identifier?(term()) :: boolean()
  def identifier?(value) when is_binary(value), do: Regex.match?(@identifier, value)
  def identifier?(_other), do: false

  @doc "`value` when it is a bounded identifier, else `nil`."
  @spec identifier(term()) :: String.t() | nil
  def identifier(value), do: if(identifier?(value), do: value)

  # A MODEL id has one more shape than the other identifiers: a provider-qualified or path-qualified id
  # (`vendor/claude-haiku-5-5`, `publishers/vendor/models/claude-3-5-sonnet-v2@20241022`) and a pinned
  # version (`@20241022`, `@latest`). Each segment is the plain identifier alphabet and starts with a letter or
  # digit, so `..`, a leading or doubled `/` and a path escape never match; at most four segments; the `@` is
  # allowed ONLY as the last thing, followed by exactly eight digits or `latest`, so an email address
  # (`name@example.com`) never matches; 100 bytes at most (the lookahead). Anchored at both ends.
  @model_identifier ~r/\A(?=[\s\S]{1,100}\z)[A-Za-z0-9][A-Za-z0-9._:\-]*(?:\/[A-Za-z0-9][A-Za-z0-9._:\-]*){0,3}(?:@(?:[0-9]{8}|latest))?\z/

  @doc "Is `value` a bounded model identifier (see the pattern above)?"
  @spec model_identifier?(term()) :: boolean()
  def model_identifier?(value) when is_binary(value), do: Regex.match?(@model_identifier, value)
  def model_identifier?(_other), do: false

  @doc "`value` when it is a bounded model identifier, else `nil`."
  @spec model_identifier(term()) :: String.t() | nil
  def model_identifier(value), do: if(model_identifier?(value), do: value)

  @doc """
  The validated trace context: `%{org_id: uuid_string | nil, agent: identifier | nil}`.
  Anything that is not exactly that (a non-UUID org, an agent label outside the identifier
  pattern, a non-map context) becomes `nil` in its slot.
  """
  @spec context(term()) :: %{org_id: String.t() | nil, agent: String.t() | nil}
  def context(%{} = ctx) do
    %{org_id: uuid(Map.get(ctx, :org_id)), agent: identifier(Map.get(ctx, :agent))}
  end

  def context(_other), do: %{org_id: nil, agent: nil}

  defp uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp uuid(_other), do: nil

  @doc """
  Run `fun` (the one provider dispatch) under the trace and return its result unchanged.

  `kind` is `:complete | :embed`; `payload` the sealed `%MaskedPayload{}`; `config` the
  provider config; `ctx` the raw trace context (validated here with `context/1`).
  """
  @spec span(module(), :complete | :embed, MaskedPayload.t(), map(), term(), (-> result)) :: result
        when result: term()
  def span(provider, kind, payload, config, ctx, fun) when is_function(fun, 0) do
    ref = make_ref()
    key = {__MODULE__, ref}

    try do
      traced(key, provider, kind, payload, config, ctx, fun)
    rescue
      exception ->
        stacktrace = __STACKTRACE__

        case Process.get(key) do
          # The trace failed after the call returned: the result is the call's, untouched.
          {:done, result} ->
            report(exception)
            result

          {:done, result, _outcome} ->
            report(exception)
            result

          # The CALL raised. Not ours to swallow, and never to run a second time.
          :running ->
            reraise exception, stacktrace

          # The trace failed before the call began: run it, untraced.
          nil ->
            report(exception)
            fun.()
        end
    after
      Process.delete(key)
    end
  end

  defp traced(key, provider, kind, payload, config, ctx, fun) do
    ctx = context(ctx)
    call_id = Ash.UUIDv7.generate()
    requested = model_identifier(requested_model(payload, config))
    provider_name = identifier(inspect(provider))

    start_meta = %{
      call_id: call_id,
      kind: kind,
      org_id: ctx.org_id,
      agent: ctx.agent,
      provider: provider_name,
      model_requested: requested,
      payload: MaskedPayload.summary(payload)
    }

    start_attrs = %{
      "samen.ai.call_id" => call_id,
      "samen.ai.kind" => Atom.to_string(kind),
      "samen.org_id" => ctx.org_id,
      "samen.ai.agent" => ctx.agent,
      "gen_ai.system" => provider_name,
      "gen_ai.request.model" => requested,
      "samen.ai.segments" => start_meta.payload.segments,
      "samen.ai.turns" => start_meta.payload.turns,
      "samen.ai.tools" => start_meta.payload.tools
    }

    # The call's own error, exit or throw never travels through the OpenTelemetry span: `:otel_tracer.with_span/4`
    # records an exception's message and stacktrace on the span, and an exit reason can embed the request.
    # `event_span/5` hands it back as a value, the span closes with a kind-only status, and it is re-raised below.
    outcome =
      Samen.Tracer.with_model_call_span("samen.ai.model_call", compact(start_attrs), fn ->
        outcome = event_span(key, start_meta, provider, requested, fun)

        end_attrs =
          case outcome do
            {:raised, kind, _reason, _stacktrace} ->
              %{"samen.ai.outcome" => "error", "samen.ai.error_kind" => "exception_#{kind}"}

            {:returned, _result} ->
              end_attrs(Process.get(key))
          end

        {outcome, compact(end_attrs)}
      end)

    case outcome do
      {:raised, kind, reason, stacktrace} ->
        :erlang.raise(kind, reason, stacktrace)

      {:returned, result} ->
        # After the spans close, so a failing write is never an exception inside them. A failure
        # here reaches `span/6`'s guard, which returns `result`.
        with {:done, _result, out} <- Process.get(key), do: record(call_id, kind, ctx, provider_name, out)
        result
    end
  end

  # The telemetry start/stop/exception events, emitted by hand instead of `:telemetry.span/3`: its
  # `:exception` event carries the raw reason and the stacktrace, and an exit reason can embed the request
  # (a `GenServer.call` timeout names the message it sent). Here the exception event carries the start
  # metadata plus `exception_kind` (`:error | :exit | :throw`) and nothing the call produced. `event_span/5`
  # returns `{:returned, result}` or `{:raised, kind, reason, stacktrace}`; the caller re-raises the latter
  # unchanged, so the caller of `span/6` sees exactly what it would untraced.
  defp event_span(key, start_meta, provider, requested, fun) do
    meta = Map.put(start_meta, :telemetry_span_context, make_ref())
    started = System.monotonic_time()
    :telemetry.execute(@event ++ [:start], %{monotonic_time: started, system_time: System.system_time()}, meta)
    Process.put(key, :running)

    try do
      fun.()
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__

        :telemetry.execute(
          @event ++ [:exception],
          %{duration: System.monotonic_time() - started, monotonic_time: System.monotonic_time()},
          Map.put(meta, :exception_kind, kind)
        )

        {:raised, kind, reason, stacktrace}
    else
      result -> finish(key, meta, provider, requested, started, result)
    end
  end

  defp finish(key, meta, provider, requested, started, result) do
    # The result is the call's from here on: whatever fails below, `span/6` returns it.
    Process.put(key, {:done, result})
    out = result |> outcome(provider, requested) |> Map.put(:latency_ms, elapsed_ms(started))
    Process.put(key, {:done, result, out})
    now = System.monotonic_time()

    :telemetry.execute(
      @event ++ [:stop],
      Map.merge(%{duration: now - started, monotonic_time: now}, out.measurements),
      Map.merge(meta, out.metadata)
    )

    {:returned, result}
  end

  defp elapsed_ms(started),
    do: System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

  @default_retention_days 30
  @max_retention_days 365

  @doc "The default retention window, in days."
  @spec default_retention_days() :: pos_integer()
  def default_retention_days, do: @default_retention_days

  @doc "The largest retention window, in days."
  @spec max_retention_days() :: pos_integer()
  def max_retention_days, do: @max_retention_days

  @doc """
  The validated trace configuration: `%{retention_days: n}`. `opts` override
  `config :samen_core, Samen.AI.Trace` (`retention_days:`, default 30). Raises `ArgumentError`
  unless the window is an integer in 1..365: an unbounded or zero window is a configuration
  mistake to refuse at boot, not to guess at. A price table `Samen.AI.Cost.table/1` cannot read is refused too.
  """
  @spec config!(keyword()) :: %{retention_days: pos_integer(), prices: map() | [map()]}
  def config!(opts \\ []) do
    configured = Application.get_env(:samen_core, __MODULE__, [])
    days = Keyword.get(opts, :retention_days) || Keyword.get(configured, :retention_days) || @default_retention_days

    unless is_integer(days) and days >= 1 and days <= @max_retention_days do
      raise ArgumentError,
            "Samen.AI.Trace: retention_days: #{inspect(days)} — expected an integer in 1..#{@max_retention_days}. " <>
              "Model-call rows are bounded by design."
    end

    prices = Keyword.get(opts, :prices, Keyword.get(configured, :prices, %{}))
    unless is_list(prices), do: validate_prices!(prices)

    case Samen.AI.Cost.table(prices: prices, currency: Keyword.get(opts, :currency, Keyword.get(configured, :currency))) do
      {:ok, _table} -> :ok
      {:error, why} -> raise ArgumentError, "Samen.AI.Trace: #{why}."
    end

    %{retention_days: days, prices: prices}
  end

  @price_keys [:input_per_mtok, :cached_input_per_mtok, :output_per_mtok]
  @write_key :cache_write_per_mtok

  defp validate_prices!(prices) when is_map(prices) and not is_struct(prices) do
    Enum.each(prices, fn
      {model, %{} = entry} when is_binary(model) and not is_struct(entry) ->
        unless model_identifier?(model) and Enum.sort(Map.keys(entry) -- [@write_key]) == Enum.sort(@price_keys) and
                 Enum.all?(Map.values(entry), &(match?(%Decimal{coef: coef} when is_integer(coef), &1) and Decimal.compare(&1, 0) != :lt)) do
          bad_prices!("the entry for #{inspect(model)} must be exactly #{inspect(@price_keys)}, with or without #{inspect(@write_key)}, each a non-negative Decimal")
        end

      {model, _entry} ->
        bad_prices!("#{inspect(model)} is not a bounded model id with a price map")
    end)
  end

  defp validate_prices!(_other), do: bad_prices!("must be a map of model id => price map")

  defp bad_prices!(why), do: raise(ArgumentError, "Samen.AI.Trace: prices: #{why}.")

  @doc """
  The cost of one call, from `prices` (default: the configured ones): `{:ok, Decimal}`, `:unpriced`, or a tagged
  error. It never raises.

  `call` is any map with `:model` and the three token counts (`:input_tokens`, `:cached_input_tokens`,
  `:output_tokens`), such as an `ai_model_call` row. Each bucket is priced by its own per-million rate and
  the three are summed exactly with `Decimal`, never a float. A model with no price entry, or no model at
  all, is `:unpriced`: its tokens are still counted, and no cost is made up.

  `:cache_write_input_tokens`, where the call has it and the price a rate for it (`cache_write_per_mtok`), is the part of the input tokens
  priced at that rate. A call without it is priced as if nothing was written to the cache.

  `{:error, :invalid_prices}`: the price map (configured or handed in) is not the shape `config!/1` accepts, or a
  rate cannot be multiplied. `{:error, :invalid_tokens}`: a priced call whose three counts are not all
  non-negative integers (a row with a nil count). Only the `prices` key of the configuration is read, so an
  unrelated bad value there (a retention window outside 1..365) never reaches the cost.

  A list of dated entries (`Samen.AI.Cost`) also needs the call's `:provider` and `:inserted_at`; a call without them is `:unpriced`.
  """
  @spec cost(term(), map() | [map()] | nil) :: {:ok, Decimal.t()} | :unpriced | {:error, :invalid_prices | :invalid_tokens}
  def cost(call, prices \\ nil) do
    prices = if is_nil(prices), do: configured_prices(), else: prices
    if is_list(prices), do: dated_cost(call, prices), else: map_cost(call, prices)
  end

  # The currency plays no part in the cost of one call; the table asks for one with a list.
  defp dated_cost(call, prices) do
    case {Samen.AI.Cost.table(prices: prices, currency: "XXX"), call} do
      {{:error, _why}, _call} -> {:error, :invalid_prices}
      {{:ok, table}, %{provider: provider, model: model, inserted_at: %DateTime{} = at}} -> dated_cost(table, provider, model, at, call)
      {{:ok, _table}, _call} -> :unpriced
    end
  end

  defp dated_cost(table, provider, model, at, call) do
    counts = counts(call)

    case Samen.AI.Cost.price(table, provider, model, DateTime.to_date(at), counts || {0, 0, 0}) do
      {:ok, amount} when counts != nil -> {:ok, Decimal.new(1, amount, -12)}
      {:ok, _amount} -> {:error, :invalid_tokens}
      :unpriced -> :unpriced
    end
  end

  # `{input, cached input, output, written to the cache}`, or `nil` when one of them is not a count.
  defp counts(call) do
    input = Map.get(call, :input_tokens)
    counts = [input, Map.get(call, :cached_input_tokens), Map.get(call, :output_tokens), Map.get(call, :cache_write_input_tokens) || 0]
    if Enum.all?(counts, &(is_integer(&1) and &1 >= 0)) and List.last(counts) <= input, do: List.to_tuple(counts)
  end

  defp map_cost(call, prices) do
    with {:ok, prices} <- checked_prices(prices) do
      case priced_entry(prices, call) do
        nil -> :unpriced
        entry -> price_call(call, entry)
      end
    end
  end

  defp configured_prices do
    case Application.get_env(:samen_core, __MODULE__, []) do
      configured when is_list(configured) -> Keyword.get(configured, :prices, %{})
      _not_a_keyword_list -> :invalid
    end
  end

  defp checked_prices(prices) do
    validate_prices!(prices)
    {:ok, prices}
  rescue
    _ in [ArgumentError, Decimal.Error] -> {:error, :invalid_prices}
  end

  defp priced_entry(prices, %{} = call), do: Map.get(prices, Map.get(call, :model))
  defp priced_entry(_prices, _call), do: nil

  defp price_call(call, %{input_per_mtok: i, cached_input_per_mtok: c, output_per_mtok: o} = entry) do
    if counts = counts(call) do
      {input, cached, output, written} = counts

      total =
        [{input - written, i}, {cached, c}, {output, o}, {written, Map.get(entry, @write_key, i)}]
        |> Enum.map(fn {tokens, rate} -> tokens |> Decimal.new() |> Decimal.mult(rate) |> Decimal.div(1_000_000) end)
        |> Enum.reduce(&Decimal.add/2)

      {:ok, total}
    else
      {:error, :invalid_tokens}
    end
  rescue
    Decimal.Error -> {:error, :invalid_prices}
  end

  @doc "The retention spec for `ai_model_call` (a `:delete` on `inserted_at`), for the window `config!/1` gives."
  @spec retention_specs(keyword()) :: [Samen.Retention.Spec.t()]
  def retention_specs(opts \\ []) do
    %{retention_days: days} = config!(opts)

    [
      %Samen.Retention.Spec{
        resource: Samen.AI.ModelCall,
        ttl_seconds: days * 86_400,
        action: :delete,
        timestamp_field: :inserted_at
      }
    ]
  end

  @doc """
  Merge the model-call retention spec into `:samen_core, :retention_specs` (the registry the daily
  `Samen.Retention.SweepWorker` sweeps). A host entry for the same resource wins only when its window is
  within the bound; an over-long host entry RAISES (fail-honest). Idempotent.
  """
  @spec install_retention_specs(keyword()) :: [Samen.Retention.Spec.t()]
  def install_retention_specs(opts \\ []) do
    specs = retention_specs(opts)
    existing = Application.get_env(:samen_core, :retention_specs, [])
    ours = MapSet.new(specs, & &1.resource)

    host =
      Enum.filter(existing, fn spec ->
        normalized = Samen.Retention.Spec.normalize(spec)

        if MapSet.member?(ours, normalized.resource) do
          ttl = normalized.ttl_seconds

          unless is_integer(ttl) and ttl > 0 and ttl <= @max_retention_days * 86_400 do
            raise ArgumentError,
                  "Samen.AI.Trace: the host's :retention_specs entry for " <>
                    "#{inspect(normalized.resource)} has ttl_seconds #{inspect(ttl)}, outside " <>
                    "1..#{@max_retention_days * 86_400}. Model-call rows are bounded by design."
          end

          true
        else
          false
        end
      end)

    host_covered = MapSet.new(host, &Samen.Retention.Spec.normalize(&1).resource)
    added = Enum.reject(specs, &MapSet.member?(host_covered, &1.resource))

    Application.put_env(:samen_core, :retention_specs, existing ++ added)
    specs
  end

  @doc """
  Is a model-call row store configured (`config :samen_core, :samen_ai_model_call_repo`)? Read at
  run time. `false` means no row is written and no query is made for a call; the telemetry event
  and the span are still emitted.
  """
  @spec store_configured?() :: boolean()
  def store_configured?, do: Application.get_env(:samen_core, :samen_ai_model_call_repo) != nil

  # The row is written only on a connection that is NOT inside a database transaction: a failed INSERT
  # inside the caller's transaction aborts it (Postgres has no per-statement recovery without a
  # savepoint), and a row written in it would vanish with a rollback. So a call made inside a
  # transaction (a host write tool the agent loop runs in its decision transaction, say) is traced by
  # event and span only, and `[:samen, :ai, :model_call, :row_skipped]` counts the row that was not
  # written. Reasons are a closed set (`:in_transaction`).
  defp record(call_id, kind, ctx, provider_name, out) do
    if store_configured?() do
      if store_repo().in_transaction?() do
        :telemetry.execute(@row_skipped_event, %{count: 1}, %{call_id: call_id, kind: kind, reason: :in_transaction})
      else
        write_row(call_id, kind, ctx, provider_name, out)
      end
    end

    :ok
  end

  defp store_repo, do: AshPostgres.DataLayer.Info.repo(Samen.AI.ModelCall, :mutate)

  defp write_row(call_id, kind, ctx, provider_name, out) do
    %{measurements: m, metadata: meta} = out

    Samen.AI.ModelCall
    |> Ash.Changeset.for_create(:record, %{
      id: call_id,
      org_id: ctx.org_id,
      kind: kind,
      agent: ctx.agent,
      provider: provider_name,
      model: meta.model,
      input_tokens: m.input_tokens,
      cached_input_tokens: m.cached_input_tokens,
      output_tokens: m.output_tokens,
      cache_write_input_tokens: Map.get(m, :cache_write_input_tokens),
      latency_ms: out.latency_ms,
      outcome: meta.outcome,
      error_kind: meta.error_kind && Atom.to_string(meta.error_kind),
      simulated: meta.simulated
    })
    # authz-scope: kernel write of a trace row. The writer is the chokepoint, not an actor; the
    # row names the org the call was made for, and that org is the scope's, never a caller's option.
    |> Ash.create!(authorize?: false)
  end

  # Telemetry/OTel attribute values must be present: nil entries are dropped, never stored.
  defp compact(attrs), do: attrs |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()

  defp end_attrs({:done, _result, %{measurements: m, metadata: meta}}) do
    %{
      "gen_ai.response.model" => meta.model,
      "gen_ai.usage.input_tokens" => m.input_tokens,
      "gen_ai.usage.output_tokens" => m.output_tokens,
      "samen.ai.cached_input_tokens" => m.cached_input_tokens,
      "samen.ai.cache_write_input_tokens" => Map.get(m, :cache_write_input_tokens),
      "samen.ai.outcome" => Atom.to_string(meta.outcome),
      "samen.ai.error_kind" => meta.error_kind && Atom.to_string(meta.error_kind),
      "samen.ai.simulated" => meta.simulated
    }
  end

  defp end_attrs(_state), do: %{}

  # What the raw dispatch result says, BEFORE `error_usage/2` narrows it, so a failed call that
  # spent tokens is counted. Pure; never reads a segment or a completion's text.
  defp outcome({:ok, %Completion{} = completion}, provider, requested),
    do: done(:ok, nil, completion.usage, model_identifier(completion.model) || requested, simulated(provider))

  defp outcome({:ok, _vectors}, provider, requested),
    do: done(:ok, nil, %{}, requested, simulated(provider))

  defp outcome({:error, reason}, provider, requested),
    do: done(:error, reason, %{}, requested, simulated(provider))

  defp outcome({:error, reason, usage}, provider, requested),
    do: done(:error, reason, usage, requested, simulated(provider))

  defp outcome(_other, provider, requested),
    do: done(:error, :unknown, %{}, requested, simulated(provider))

  defp done(outcome, reason, usage, model, simulated) do
    %{
      measurements: usage_counts(usage),
      metadata: %{
        model: model,
        outcome: outcome,
        error_kind: reason && Samen.AI.Agent.safe_error_kind(reason),
        simulated: simulated
      }
    }
  end

  defp simulated(provider), do: Samen.AI.Chokepoint.simulated_provider?(provider)

  defp usage_counts(usage) when is_map(usage) and not is_struct(usage) do
    counts = %{
      input_tokens: count(usage, :input_tokens),
      cached_input_tokens: count(usage, :cached_input_tokens),
      output_tokens: count(usage, :output_tokens)
    }

    # Part of the input tokens; left out when the provider does not say it, or says more than there are.
    case usage do
      %{cache_write_input_tokens: n} when is_integer(n) and n >= 0 and n <= counts.input_tokens -> Map.put(counts, :cache_write_input_tokens, n)
      _ -> counts
    end
  end

  defp usage_counts(_other), do: %{input_tokens: 0, cached_input_tokens: 0, output_tokens: 0}

  defp count(usage, key) do
    case Map.get(usage, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  # The model recorded: the completion's own, else the one asked for (the sealed meta's, else
  # the config's); recorded only when it is a bounded identifier.
  defp requested_model(%MaskedPayload{} = payload, config) do
    case payload.meta do
      %{model: model} -> model
      _ -> config_model(config)
    end
  end

  defp config_model(%{model: model}), do: model
  defp config_model(_config), do: nil

  defp report(exception) do
    Samen.Observability.Failure.report_write(:ai_model_call_trace, nil, exception)
  end
end
