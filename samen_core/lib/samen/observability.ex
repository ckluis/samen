defmodule Samen.Observability do
  @moduledoc """
  One-call observability wiring for a Samen host app (WS-D D1.1; ADR-022).

  `child_specs/2` returns the supervised pieces a builder splices into
  `Application.start/2` — the OTel-Ecto telemetry attach, the metrics contention
  handlers, and any configured wide-event sinks — so the observability plane the
  guides describe (`docs/observability-guide.md`) is wired in ONE line instead of
  hand-copied setup calls:

      def start(_type, _args) do
        children =
          Samen.Observability.child_specs(:my_app) ++
            [MyApp.Repo, {Oban, ...}, MyAppWeb.Endpoint]

        Supervisor.start_link(children, strategy: :one_for_one)
      end

  ## The un-forgettable `db_statement: :disabled` (the trap this kills)

  `OpentelemetryEcto` records SQL text into trace spans unless `db_statement:
  :disabled` — on a Samen substrate that surface must be proven token-only, so
  the posture is categorical (doc §runs 4a; `no_plaintext_pii` LogTelemetry
  tier). Before this helper, a builder had to remember to write
  `OpentelemetryEcto.setup([:app, :repo], db_statement: :disabled)` by hand and
  forgetting the option only surfaced LATER, at CI time.

  This module **owns** the `db_statement: :disabled` default and makes it
  structurally un-removable:

    * the returned OTel-Ecto child spec always carries `db_statement: :disabled`
      in its start MFA (inspectable — the D1.1 unit test asserts it);
    * `attach_otel_ecto/2` refuses to start with any other value — a sabotaged
      spec (option removed or flipped to `:enabled`) raises a named error at
      boot instead of leaking silently (fail-loud red-path);
    * a host app config (`config :my_app, :opentelemetry_ecto, db_statement: …`)
      that contradicts `:disabled` raises at `child_specs/2` build time, naming
      the offending key.

  ## What is wired

  1. **OTel-Ecto** — `OpentelemetryEcto.setup(prefix, db_statement: :disabled)`
     as a setup-only child (`:ignore` after attach; idempotent on restart).
     Default event prefix is `[otp_app, :repo]`; override with `:repo_event_prefix`.
  2. **Metrics contention handlers** — `Samen.Metrics.ContentionHandlers.attach/1`
     with the same repo prefix (pool-saturation + Oban stop/exception signals,
     T2.8). Opt out with `metrics: false`.
  3. **Metrics EGRESS (Prometheus) — OFF by default (WS-F5 F5.1).** When the
     `metrics_egress?` flag is set, a Prometheus reporter child is started with
     `Samen.Metrics.definitions/0` (the bounded-cardinality metric set that was
     defined but unreported). The `/metrics` HTTP surface is served by the
     framework `Samen.Web.MetricsController` (mounted with `samen_metrics_route/0`).
     The flag is OFF by default, so a host that does not opt in gets the EXACT same
     child list as before this unit (the F5.1 no-op-when-off test asserts this).
     Enable it per host in prod:

         # config/runtime.exs (the --deploy layer maps an OS env var to it):
         if System.get_env("SAMEN_METRICS_ENABLED") in ~w(true 1) do
           config :my_app, Samen.Observability,
             metrics_egress?: true,
             prometheus_reporter: TelemetryMetricsPrometheus.Core,
             prometheus_name: :my_app_prometheus
         end

     FAIL-HONEST: when the flag is on but the reporter module is not loadable
     (the dep was not added), `child_specs/2` RAISES a named error rather than
     booting an app that claims metrics egress but exports nothing.
  4. **LiveView + request wide events — ON by default (ADR-052 §2.1).**
     `Samen.Observability.LiveTelemetry` turns each LiveView `mount`/`handle_params`/
     `handle_event` (and LiveComponent `handle_event`) callback and each endpoint request
     into ONE bounded `Samen.WideEvent`. Opt out with `request_events: false`.
  4b. **One instance per database — ON for a serving instance (ADR-054).** `Samen.SingleNode` refuses to boot
     clustered, disconnects a visible Erlang peer and detects a second instance on the same database.
  4a. **Nested-value-safe param logging — ON by default (ADR-052 §2.1.2).**
     `Samen.Observability.ParamFilter` wraps Phoenix's and LiveView's param-logging handlers
     so a kept `filter_parameters` key keeps only a scalar value, never a nested map/list
     (`id[x]=alice@…`). Opt out with `param_filter: false`.
  5. **Oban job spans — ON by default (ADR-052 §2.1).** `Samen.Observability.JobSpans`
     opens an `oban.job` span per job execution, parented on the trace context
     `Samen.Jobs.enqueue_in_tx/4` stamps into the job's meta. Opt out with `job_spans: false`.
  5a. **Session replay capture — OFF by default (ADR-052 §2.2, P2).** With `replay: true` (or
     a keyword list of `Samen.Replay.config!/1` options: `:sample_rate`, `:max_frames`,
     `:max_bytes`, `:max_sessions`, `:retention_days`, `:flag_opts`), a
     `Samen.Replay.Supervisor` child owns the in-flight buffer, the session monitor and the
     event handler. Off (the default), no capture child is started.
     Capture then still needs the org's `samen.replay` flag ON (per-org opt-in).
  5b. **Session replay retention — ON wherever the replay tables are mounted (ADR-052 §2.4).**
     When `config :samen_core, :samen_replay_repo` names the host's repo, one transient child
     installs the replay retention specs (`replay:`'s `:retention_days`, default 14, max 90)
     into the regular `:retention_specs` registry, whether or not capture is on.
  5c. **Model-call trace retention — ON wherever the trace table is mounted (ADR-043 §3.2c).**
     When `config :samen_core, :samen_ai_model_call_repo` names the host's repo, one transient child
     installs the `ai_model_call` retention spec (`config :samen_core, Samen.AI.Trace, retention_days:`,
     default 30, boot raises outside 1..365) into the regular `:retention_specs` registry.
  6. **Wide-event sinks** — none by default (matching the reference verticals:
     sinks are a debug surface attached on demand). Opt in with
     `wide_event_sinks: [:in_memory | :file]` or
     `config :my_app, Samen.Observability, wide_event_sinks: [...]`.

  `Samen.Tracer` needs no supervision — it is a macro layer over the OTel API;
  the SDK application starts as an ordinary dependency app.

  ## Options

    * `:repo_event_prefix` — Ecto telemetry prefix (default `[otp_app, :repo]`)
    * `:metrics` — attach the contention handlers (default `true`)
    * `:request_events` — attach the LiveView/request wide events (default `true`)
    * `:job_spans` — attach the Oban job spans (default `true`)
    * `:replay` — start the session replay capture plane (default from
      `config otp_app, Samen.Observability`, else `false`)
    * `:param_filter` — wrap Phoenix's param logging with the nested-value-safe keep-list
      (default `true`)
    * `:kms` — the KMS adapter the request events use for the actor pseudonym
      (default: the configured `Samen.Kms` adapter)
    * `:pool_saturation_threshold_ms` — forwarded to the contention handlers
    * `:wide_event_sinks` — list of `:in_memory` / `:file` (default from
      `config otp_app, Samen.Observability`, else `[]`)
    * `:metrics_egress?` — start the Prometheus reporter child (default from
      `config otp_app, Samen.Observability`, else `false`)
    * `:prometheus_reporter` — the reporter module (default
      `TelemetryMetricsPrometheus.Core`)
    * `:prometheus_name` — the reporter's registered name (default
      `:\#{otp_app}_prometheus`)
    * `:prometheus_opts` — extra opts merged into the reporter child arg
      (e.g. `:port` for the standalone `TelemetryMetricsPrometheus` server)
  """

  alias Samen.Metrics.ContentionHandlers
  alias Samen.Observability.{JobSpans, LiveTelemetry}
  alias Samen.WideEvent.Sinks

  @db_statement_posture :disabled
  @known_sinks [:in_memory, :file]

  # The OTLP exporter application/module (an Erlang module atom; a VALUE here, so samen_core
  # compiles without the dep — the host adds it when it sets OTEL_EXPORTER_OTLP_ENDPOINT).
  @otlp_exporter :opentelemetry_exporter

  # The default Prometheus reporter. A bare module alias used only as a VALUE (never
  # a remote call here) so samen_core compiles without the reporter dep present — the
  # dep is added by the host that opts into egress (the gen template's mix.exs).
  @default_reporter TelemetryMetricsPrometheus.Core

  @doc """
  The child specs wiring the observability plane for `otp_app`.

  Splice the result at the FRONT of the supervision children so telemetry
  handlers are attached before the Repo issues its first query.

  Raises `ArgumentError` if the host config declares
  `config otp_app, :opentelemetry_ecto, db_statement:` with any value other
  than `:disabled` (fail loud at build time, not at CI time).
  """
  @spec child_specs(atom(), keyword()) :: [Supervisor.child_spec()]
  def child_specs(otp_app, opts \\ []) when is_atom(otp_app) and is_list(opts) do
    assert_host_config_posture!(otp_app)

    prefix = Keyword.get(opts, :repo_event_prefix, [otp_app, :repo])

    single_node_specs(otp_app, opts) ++
      [otel_ecto_spec(otp_app, prefix)] ++
      ai_model_call_retention_specs(otp_app) ++
      metrics_specs(otp_app, prefix, opts) ++
      request_event_specs(otp_app, opts) ++
      param_filter_specs(otp_app, opts) ++
      job_span_specs(otp_app, opts) ++
      replay_retention_specs(otp_app, opts) ++
      replay_specs(otp_app, opts) ++
      prometheus_specs(otp_app, opts) ++
      wide_event_sink_specs(otp_app, opts)
  end

  # ADR-054 — the one-instance-per-database guard. Armed only for a SERVING instance (`Samen.SingleNode.serving?/2`),
  # so mix tasks, tests, migrations and release `eval` never start it. `single_node: false` is for a unit test of the
  # other specs, not for a deployment.
  defp single_node_specs(otp_app, opts) do
    if Keyword.get(opts, :single_node, true), do: Samen.SingleNode.child_specs(otp_app, opts), else: []
  end

  # ---------------------------------------------------------------------------
  # LiveView + request wide events (ADR-052 §2.1; ON by default)
  # ---------------------------------------------------------------------------

  defp request_event_specs(otp_app, opts) do
    if Keyword.get(opts, :request_events, true) do
      [
        %{
          id: {__MODULE__, :request_events, otp_app},
          start: {__MODULE__, :attach_request_events, [Keyword.take(opts, [:kms])]},
          restart: :transient,
          type: :worker
        }
      ]
    else
      []
    end
  end

  @doc false
  @spec attach_request_events(keyword()) :: :ignore
  def attach_request_events(opts) do
    case LiveTelemetry.attach(opts) do
      :ok -> :ignore
      {:error, :already_exists} -> :ignore
    end
  end

  # ---------------------------------------------------------------------------
  # Nested-value-safe param logging (ADR-052 §2.1.2 item 2; ON by default)
  # ---------------------------------------------------------------------------

  defp param_filter_specs(otp_app, opts) do
    if Keyword.get(opts, :param_filter, true) do
      [
        %{
          id: {__MODULE__, :param_filter, otp_app},
          start: {__MODULE__, :install_param_filter, []},
          restart: :transient,
          type: :worker
        }
      ]
    else
      []
    end
  end

  @doc false
  @spec install_param_filter() :: :ignore
  def install_param_filter do
    _ = Samen.Observability.ParamFilter.install()
    :ignore
  end

  # ---------------------------------------------------------------------------
  # Oban job spans (ADR-052 §2.1; ON by default)
  # ---------------------------------------------------------------------------

  defp job_span_specs(otp_app, opts) do
    if Keyword.get(opts, :job_spans, true) do
      [
        %{
          id: {__MODULE__, :job_spans, otp_app},
          start: {__MODULE__, :attach_job_spans, []},
          restart: :transient,
          type: :worker
        }
      ]
    else
      []
    end
  end

  @doc false
  @spec attach_job_spans() :: :ignore
  def attach_job_spans do
    case JobSpans.attach() do
      :ok -> :ignore
      {:error, :already_exists} -> :ignore
    end
  end

  # ---------------------------------------------------------------------------
  # Session replay capture (ADR-052 §2.2, P2; OFF by default)
  # ---------------------------------------------------------------------------

  defp replay_specs(otp_app, opts) do
    cfg = Application.get_env(otp_app, __MODULE__, [])

    case fetch_opt(opts, cfg, :replay, false) do
      off when off in [false, nil] ->
        []

      true ->
        [replay_child([])]

      replay_opts when is_list(replay_opts) ->
        [replay_child(replay_opts)]

      other ->
        raise ArgumentError,
              "Samen.Observability: replay: #{inspect(other)} — expected false, true or a " <>
                "keyword list of Samen.Replay options."
    end
  end

  # Replay RETENTION does not depend on capture (ADR-052 §2.4.1): wherever the replay tables are
  # mounted — the host points `config :samen_core, :samen_replay_repo` at its repo — the replay
  # retention specs join the host's regular retention registry (`:samen_core,
  # :retention_specs`, swept by the daily `Samen.Retention.SweepWorker`) at boot, whether or
  # not `replay:` turns capture on. Turning capture off (or never on) must not stop the rows
  # already stored from being pruned. The window is the `replay:` option list's
  # `retention_days` when one is given, else the default; it is validated here, at build time.
  defp replay_retention_specs(otp_app, opts) do
    if Application.get_env(:samen_core, :samen_replay_repo) do
      days =
        case fetch_opt(opts, Application.get_env(otp_app, __MODULE__, []), :replay, false) do
          replay_opts when is_list(replay_opts) ->
            Keyword.get(replay_opts, :retention_days, Samen.Replay.default_retention_days())

          _ ->
            Samen.Replay.default_retention_days()
        end

      %{retention_days: days} = Samen.Replay.config!(retention_days: days)

      [
        %{
          id: {__MODULE__, :replay_retention, otp_app},
          start: {__MODULE__, :install_replay_retention, [[retention_days: days]]},
          restart: :transient,
          type: :worker
        }
      ]
    else
      []
    end
  end

  @doc false
  @spec install_replay_retention(keyword()) :: :ignore
  def install_replay_retention(opts) do
    _ = Samen.Replay.install_retention_specs(opts)
    :ignore
  end

  # Model-call trace retention (plan O1; ADR-052 amendment): wherever the host mounts `ai_model_call`
  # (`config :samen_core, :samen_ai_model_call_repo`), one transient child installs the retention spec
  # into the regular `:retention_specs` registry. The window (`config :samen_core, Samen.AI.Trace,
  # retention_days:`) is validated here, at build time: outside 1..365 raises before the supervisor starts.
  defp ai_model_call_retention_specs(otp_app) do
    if Samen.AI.Trace.store_configured?() do
      %{retention_days: days} = Samen.AI.Trace.config!()

      [
        %{
          id: {__MODULE__, :ai_model_call_retention, otp_app},
          start: {__MODULE__, :install_ai_model_call_retention, [[retention_days: days]]},
          restart: :transient,
          type: :worker
        }
      ]
    else
      []
    end
  end

  @doc false
  @spec install_ai_model_call_retention(keyword()) :: :ignore
  def install_ai_model_call_retention(opts) do
    _ = Samen.AI.Trace.install_retention_specs(opts)
    :ignore
  end

  # Validate at BUILD time (fail-honest: an over-long retention window raises here, before the
  # supervisor ever starts), then hand the supervisor the same options.
  defp replay_child(replay_opts) do
    _ = Samen.Replay.config!(replay_opts)
    {Samen.Replay.Supervisor, replay_opts}
  end

  # ---------------------------------------------------------------------------
  # Prod Logger level from an env var, clamped (ADR-052 §2.1.2 item 3)
  # ---------------------------------------------------------------------------

  @prod_log_levels ~w(info notice warning error critical alert emergency none)

  @doc """
  The Logger level for a prod `config/runtime.exs` driven by an env var, CLAMPED to `:info` or
  above: a recognised level at or above `:info` is honoured, anything else (`"debug"`, unset,
  garbage) is `:info`. The `:logger` `no_plaintext_pii` tier accepts this call as a runtime
  level and refuses any other non-literal one:

      config :logger, level: Samen.Observability.prod_log_level(System.get_env("LOG_LEVEL"))
  """
  @spec prod_log_level(String.t() | nil) :: Logger.level() | :none
  def prod_log_level(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      level when level in @prod_log_levels -> String.to_existing_atom(level)
      _ -> :info
    end
  end

  def prod_log_level(_), do: :info

  # ---------------------------------------------------------------------------
  # OTLP trace exporter (ADR-052 §2.1 — the --deploy runtime layer; fail-honest)
  # ---------------------------------------------------------------------------

  @doc """
  The runtime config that turns trace export ON for an `OTEL_EXPORTER_OTLP_ENDPOINT`
  (ADR-052 §2.1; called from the `--deploy` `config/runtime.exs`).

  Returns `[]` for a `nil`/empty endpoint — the exporter stays `traces_exporter: :none`, the
  framework default. For a set endpoint it returns the `{app, keyword}` pairs that select the
  OTLP exporter (`:opentelemetry` batch processor + `:opentelemetry_exporter` endpoint).

  FAIL-HONEST (ADR-024): if the endpoint is set but the `opentelemetry_exporter` dependency is
  not loadable it RAISES, naming the dependency, rather than booting an app whose operator
  believes traces are exported while every span is dropped.

  `:loadable?` (a 1-arity predicate over a module) is injectable for tests.
  """
  @spec otlp_runtime_config(String.t() | nil, keyword()) :: [{atom(), keyword()}]
  def otlp_runtime_config(endpoint, opts \\ [])

  def otlp_runtime_config(endpoint, _opts) when endpoint in [nil, ""], do: []

  def otlp_runtime_config(endpoint, opts) when is_binary(endpoint) do
    loadable? = Keyword.get(opts, :loadable?, &Code.ensure_loaded?/1)

    unless loadable?.(@otlp_exporter) do
      raise ArgumentError,
            "Samen.Observability: OTEL_EXPORTER_OTLP_ENDPOINT is set (#{inspect(endpoint)}) but " <>
              "the OTLP exporter #{inspect(@otlp_exporter)} is not available. Add " <>
              "{:opentelemetry_exporter, \"~> 1.8\"} to your deps, or unset the endpoint. " <>
              "Refusing to boot an app that claims trace export while exporting nothing " <>
              "(fail-honest, ADR-024)."
    end

    [
      {:opentelemetry, [span_processor: :batch, traces_exporter: :otlp]},
      {@otlp_exporter, [otlp_protocol: :http_protobuf, otlp_endpoint: endpoint]}
    ]
  end

  # ---------------------------------------------------------------------------
  # OTel-Ecto (the un-forgettable db_statement: :disabled)
  # ---------------------------------------------------------------------------

  defp otel_ecto_spec(otp_app, prefix) do
    %{
      id: {__MODULE__, :otel_ecto, otp_app},
      start: {__MODULE__, :attach_otel_ecto, [prefix, [db_statement: @db_statement_posture]]},
      restart: :transient,
      type: :worker
    }
  end

  @doc """
  Setup-only child start: attaches `OpentelemetryEcto` and returns `:ignore`.

  Refuses (raises, naming the guarantee) unless `config` carries
  `db_statement: :disabled` — so a sabotaged child spec fails the boot loudly
  instead of silently recording SQL text into the trace sink.
  """
  @spec attach_otel_ecto([atom()], keyword()) :: :ignore
  def attach_otel_ecto(prefix, config) when is_list(prefix) and is_list(config) do
    case Keyword.fetch(config, :db_statement) do
      {:ok, @db_statement_posture} ->
        :ok

      {:ok, other} ->
        raise ArgumentError,
              "Samen.Observability: OpentelemetryEcto db_statement is #{inspect(other)}, " <>
                "expected :disabled. SQL text in trace spans is a plaintext-PII leak surface " <>
                "on a Samen substrate (no_plaintext_pii LogTelemetry tier) — refusing to boot."

      :error ->
        raise ArgumentError,
              "Samen.Observability: db_statement: :disabled is missing from the OpentelemetryEcto " <>
                "setup config. This helper owns that default — use " <>
                "Samen.Observability.child_specs/2 rather than hand-building the spec."
    end

    case OpentelemetryEcto.setup(prefix, config) do
      :ok -> :ignore
      # Restart-safe: the handler survives a supervisor restart of this child.
      {:error, :already_exists} -> :ignore
    end
  end

  defp assert_host_config_posture!(otp_app) do
    declared =
      otp_app
      |> Application.get_env(:opentelemetry_ecto, [])
      |> Keyword.get(:db_statement, @db_statement_posture)

    unless declared == @db_statement_posture do
      raise ArgumentError,
            "Samen.Observability: `config #{inspect(otp_app)}, :opentelemetry_ecto` declares " <>
              "db_statement: #{inspect(declared)}, expected :disabled. Fix the config — the " <>
              "observability plane will not start with SQL text recording enabled."
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Metrics (contention handlers)
  # ---------------------------------------------------------------------------

  defp metrics_specs(otp_app, prefix, opts) do
    if Keyword.get(opts, :metrics, true) do
      attach_opts =
        [repo_event_prefix: prefix] ++
          Keyword.take(opts, [:pool_saturation_threshold_ms])

      [
        %{
          id: {__MODULE__, :contention_handlers, otp_app},
          start: {__MODULE__, :attach_contention_handlers, [attach_opts]},
          restart: :transient,
          type: :worker
        }
      ]
    else
      []
    end
  end

  @doc false
  @spec attach_contention_handlers(keyword()) :: :ignore
  def attach_contention_handlers(opts) do
    # attach/1 is restart-safe: :telemetry.attach of an existing handler id
    # returns {:error, :already_exists}, which ContentionHandlers ignores.
    :ok = ContentionHandlers.attach(opts)
    :ignore
  end

  # ---------------------------------------------------------------------------
  # Metrics egress (Prometheus reporter; OFF by default — WS-F5 F5.1)
  # ---------------------------------------------------------------------------

  defp prometheus_specs(otp_app, opts) do
    cfg = Application.get_env(otp_app, __MODULE__, [])

    if egress_enabled?(opts, cfg) do
      reporter = fetch_opt(opts, cfg, :prometheus_reporter, @default_reporter)
      name = fetch_opt(opts, cfg, :prometheus_name, :"#{otp_app}_prometheus")
      extra = fetch_opt(opts, cfg, :prometheus_opts, [])

      assert_reporter_available!(reporter)

      arg = Keyword.merge([metrics: Samen.Metrics.definitions(), name: name], extra)

      # `reporter` is a runtime VALUE, so there is no compile-time coupling to the
      # reporter package. Supervisor calls `reporter.child_spec(arg)` at start.
      [{reporter, arg}]
    else
      []
    end
  end

  defp egress_enabled?(opts, cfg),
    do: !!fetch_opt(opts, cfg, :metrics_egress?, false)

  defp fetch_opt(opts, cfg, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> Keyword.get(cfg, key, default)
    end
  end

  defp assert_reporter_available!(reporter) do
    unless is_atom(reporter) and Code.ensure_loaded?(reporter) and
             function_exported?(reporter, :child_spec, 1) do
      raise ArgumentError,
            "Samen.Observability: metrics egress is enabled (metrics_egress?: true) but the " <>
              "Prometheus reporter #{inspect(reporter)} is not available. Add it to your deps " <>
              "(e.g. {:telemetry_metrics_prometheus_core, \"~> 1.1\"}) or set metrics_egress?: " <>
              "false. Refusing to boot a metrics-on app with no reporter (fail-honest — never " <>
              "claim egress while exporting nothing)."
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Wide-event sinks (opt-in; default none — a sink is a debug surface)
  # ---------------------------------------------------------------------------

  defp wide_event_sink_specs(otp_app, opts) do
    sinks =
      Keyword.get(
        opts,
        :wide_event_sinks,
        Application.get_env(otp_app, __MODULE__, [])
        |> Keyword.get(:wide_event_sinks, [])
      )

    Enum.flat_map(sinks, fn
      :in_memory ->
        [
          Sinks.InMemory,
          %{
            id: {__MODULE__, :in_memory_attach, otp_app},
            start: {__MODULE__, :attach_sink, [Sinks.InMemory, []]},
            restart: :transient,
            type: :worker
          }
        ]

      :file ->
        [
          %{
            id: {__MODULE__, :file_attach, otp_app},
            start: {__MODULE__, :attach_sink, [Sinks.File, []]},
            restart: :transient,
            type: :worker
          }
        ]

      other ->
        raise ArgumentError,
              "Samen.Observability: unknown wide-event sink #{inspect(other)} — " <>
                "supported: #{inspect(@known_sinks)} (the OTLP sink is operator-wired; " <>
                "see docs/observability-guide.md §3)."
    end)
  end

  @doc false
  @spec attach_sink(module(), keyword()) :: :ignore
  def attach_sink(Sinks.InMemory, _opts) do
    case Sinks.InMemory.attach() do
      :ok -> :ignore
      {:error, :already_exists} -> :ignore
    end
  end

  def attach_sink(Sinks.File, opts) do
    case Sinks.File.attach(opts) do
      :ok -> :ignore
      {:error, :already_exists} -> :ignore
    end
  end
end
