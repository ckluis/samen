defmodule SamenCore.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # The test harness (test/test_helper.exs) owns the Repo lifecycle so it can
    # storage_up + migrate before connections open. A host application supervises
    # its own repo; samen_core ships no runtime repo of its own.
    repo_children =
      if Application.get_env(:samen_core, :start_repo?, false) do
        [SamenCore.TestRepo]
      else
        []
      end

    # The InMemory KMS adapter needs an Agent process for its store.
    # It auto-starts on first use but supervising it here enables clean restarts
    # in test suites that stop the agent to reset state.
    kms_children = [Samen.Kms.InMemory]

    # The feature-flag evaluation cache (ADR-020 §2 decision 4; ETS owner). Like the
    # KMS agent it auto-starts on first use (Cache.get/2 lazily starts the owner),
    # but supervising it here gives a clean restart and a warm table across the suite.
    flag_cache_children = [Samen.FeatureFlags.Cache]

    # The bounded ring of messages `Samen.Delivery.LocalSink` captured (ETS owner; see its moduledoc).
    mail_ring_children = [Samen.Delivery.LocalSink.Ring]

    # Oban (T1.6 same-tx reveal-grant auto-revoke). Only supervise it here when
    # this app also supervises the repo — Oban needs a running repo. The test
    # harness starts the repo itself (start_repo? = false) and starts Oban after
    # migrating, so we skip Oban here in that case (test/test_helper.exs owns it).
    oban_children =
      if Application.get_env(:samen_core, :start_repo?, false) do
        [{Oban, Samen.Jobs.install_defaults(Application.fetch_env!(:samen_core, Oban))}]
      else
        []
      end

    # The processes that send auth mail after a request has answered (`Samen.Delivery.AuthMailer.dispatch_later/3`):
    # supervised, so a send that crashes is a child's crash, never the request's.
    # At most `Samen.Delivery.AuthMailer.max_mail_tasks/0` sends are in flight; a send past that is dropped and reported.
    mail_task_children = [
      {Task.Supervisor, name: Samen.Delivery.TaskSupervisor, max_children: Samen.Delivery.AuthMailer.max_mail_tasks()}
    ]

    # The refresh of the recorded-lost count (`Samen.Kms.RecordedLost`): one child at a time, never on a probe's or the
    # boot's own process.
    kms_task_children = [Samen.Kms.RecordedLost, Samen.Kms.Binding, Samen.Kms.Binding.Refresher]

    # The MCP server's per-key counters (ETS owner). A configured limit outside its range stops the boot here.
    _ = Samen.AI.Mcp.RateLimit.validate!()
    _ = Samen.Marketing.Campaigns.config!()
    :ok = Samen.Languages.validate!()
    :ok = Samen.TimeZones.validate!()
    mcp_children = [Samen.AI.Mcp.RateLimit]

    # whose rows a job works on, for the second lock of the database (off unless the app turns it on)
    :ok = Samen.RowSecurity.Jobs.attach()

    children =
      kms_children ++
        flag_cache_children ++ mcp_children ++ mail_ring_children ++ mail_task_children ++ kms_task_children ++ repo_children ++ oban_children

    Supervisor.start_link(children, strategy: :one_for_one, name: SamenCore.Supervisor)
  end
end
