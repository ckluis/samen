defmodule PawChart.Application do
  @moduledoc "PawChart vet-clinic OTP application (Phase-6 second-vertical thin slice, T6.2/T6.3)."
  use Application

  @impl true
  def start(_type, _args) do
    # ADR-045 §2 (V-F1) — the fail-secure tenant-auth BOOT GUARD: refuse to boot a PROD host
    # whose tenant gate is disarmed (a no-op in dev/test). Sits beside the ADR-024 prod-secret
    # raise as the framework's second boot-honest refusal.
    Samen.Web.TenantGate.assert_prod_armed!(:pawchart)

    # The keystore boot guard: a production build keeps its master key in a directory you configure
    # (SAMEN_KMS_KEY_DIR) and refuses to start without it. A no-op in dev/test.
    Samen.Kms.assert_prod_adapter_ready!()

    # The local-mail boot guard: a production build refuses to start with `Samen.Delivery.LocalSink` as a delivery
    # adapter. A no-op in dev/test.
    Samen.Delivery.ProdGuard.assert_prod_ready!()

    # Observability plane (WS-D D1.1): OTel-Ecto with the un-forgettable
    # db_statement: :disabled + metrics contention handlers, wired via the
    # framework helper instead of hand-copied setup calls. Follows the repo:
    # in :test start_repo? is false, so no Ecto telemetry exists to observe.
    repo_children =
      if Application.get_env(:pawchart, :start_repo?, true) do
        # ADR-046 §6 — activate the crypto-shred erasure arms (email_bidx tombstone +
        # file-blob delete) derived from this host's LIVE schema (the
        # Samen.Jobs.install_defaults/1 twin — no host-maintained spec list). No-op
        # under test; the completeness gate installs explicitly.
        Samen.Erasure.install_default_specs()

        Samen.Observability.child_specs(:pawchart) ++
          [
            PawChart.Repo,
            # The checks of the start: a database this app cannot run on is refused here, before a job runs or a request is answered.
            {Samen.Schema.Status, PawChart.Repo},
            # T128 + B-OBAN: install the canonical Samen queue taxonomy
            # (default_queue_config/0) AND cron (default_crontab/0) at boot — modules are
            # loaded here, unlike in config.exs. So every queue any shipped worker or
            # AshOban trigger enqueues to has a producer, and the audit-partition
            # roll-forward runs, with no host-maintained list. No-op under test
            # (plugins: false, testing: :manual).
            {Oban, :samen_core |> Application.fetch_env!(Oban) |> PawChart.Jobs.AggregateWorker.schedule() |> Samen.Jobs.install_defaults()}
          ]
      else
        []
      end

    # The web plane (PubSub + Endpoint) starts whenever the repo runs (dev/prod). In
    # :test, start_repo? is false, so the web tree is off (mirrors Driftwood's pattern).
    web_children =
      if Application.get_env(:pawchart, :start_repo?, true) do
        [{Phoenix.PubSub, name: PawChart.PubSub}, PawChartWeb.Endpoint]
      else
        []
      end

    opts = [strategy: :one_for_one, name: PawChart.Supervisor]
    Supervisor.start_link(repo_children ++ web_children, opts)
    |> Samen.Schema.Status.checked(PawChart.Repo, Application.get_env(:pawchart, :start_repo?, true))
  end
end
