defmodule Samen.Suite.Reserved do
  @moduledoc false
  # The names of the framework: `priv/samen/reserved_abbrevs.json`, a generated file with two lists (ADR-058, ADR-062).
  #
  #   * `abbrevs` (`load/0`): the abbrevs the suites' resources use in a new app. A framework resource may use its reserved abbrev
  #     although the registry names another owner for it, because an app has either the framework's resource or its own, never both
  #     under one abbrev.
  #   * `kernel` (`kernel/0`): the prefixes of the tables every app gets from the framework, and of the AI, replay and key store
  #     tables, each with the module that owns it. No module of an app may have one.
  #
  # `Samen.Abbrev.Framework` decides with them what the allocator refuses. The file is written from the declarations, never by hand:
  #
  #     mix run --no-start -e "Samen.Suite.Reserved.write!()"
  #
  # Tests compare it with the declarations, and the kernel's list with the tables of a database that has them all.

  @relative Path.join(["priv", "samen", "reserved_abbrevs.json"])
  @source Path.expand("../../../" <> @relative, __DIR__)
  @external_resource @source
  @content @source |> File.read!() |> Jason.decode!()
  @reserved Map.fetch!(@content, "abbrevs")
  @committed_kernel Map.get(@content, "kernel", %{})

  # the suites whose resources become the framework's own, with their declared defaults
  @suites [
    Samen.Scopes.Analytics,
    Samen.Scopes.Approvals,
    Samen.Scopes.Automation,
    Samen.Scopes.Billing,
    Samen.Scopes.Calendar,
    Samen.Scopes.Chat,
    Samen.Scopes.Cms,
    Samen.Scopes.Crm,
    Samen.Scopes.Docs,
    Samen.Scopes.Identity,
    Samen.Scopes.Locations,
    Samen.Scopes.Mailbox,
    Samen.Scopes.Marketing,
    Samen.Scopes.Outreach,
    Samen.Scopes.Primitives,
    Samen.Scopes.SalesOps,
    Samen.Scopes.Support,
    Samen.Scopes.Tags,
    Samen.Scopes.Views,
    Samen.Scopes.Work
  ]

  # the kernel's tables. A prefix that several tables share names the module that stands for them.
  @kernel %{
    "ach" => Samen.AuditChain.Entry,
    "aed" => Samen.AI.EvalDataset,
    "afs" => Samen.AI.Agent.FoldSource,
    "aie" => Samen.AI.Embeddings,
    "aip" => Samen.AI.Prompt,
    "akl" => Samen.AI.Agent.Kill,
    "aqb" => Samen.Aggregate.QueryLedgerRow,
    "arn" => Samen.AI.Agent.Run,
    "atn" => Samen.AI.Agent.Turn,
    "aud" => Samen.AuditEvent,
    "brc" => Samen.BreakGlass.AnchorRow,
    "brl" => Samen.BreakGlass.RevealLedgerRow,
    "dlv" => Samen.Delivery.EmailEvent,
    "era" => Samen.Erasure.Report,
    "fld" => Samen.Catalog,
    "imp" => Samen.Impersonation.Session,
    "kms" => Samen.Kms.StoreSchema,
    "mrr" => Samen.Revenue.RollupMigration,
    "npi" => Samen.NonPii.Entry,
    "osp" => Samen.OperatorPlane.Suspension,
    "paf" => Samen.Analytics.ProductEventRollupMigration,
    "pii" => Samen.Vault.VaultRow,
    "rpf" => Samen.Replay.Frame,
    "rps" => Samen.Replay.Session,
    "rvg" => Samen.Reveal.RevealGrant,
    "rvl" => Samen.Reveal.RevealAudit,
    "rvq" => Samen.Reveal.RevealRequest,
    "sam" => Samen.AI.ModelCall,
    "sas" => Samen.AI.SupportReplyDraft,
    "sch" => Samen.Schema.Version,
    "smm" => Samen.Migration.Meta,
    "tam" => Samen.Catalog,
    "tnr" => Samen.CustomObjects.Record,
    "tnt" => Samen.CustomObjects.ObjectRow,
    "whk" => Samen.Webhook.Event
  }

  @doc "The committed `%{abbrev => framework resource name}` of the suites."
  @spec load() :: %{String.t() => String.t()}
  def load, do: @reserved

  @doc "The committed `%{abbrev => module name}` of the kernel's tables."
  @spec kernel() :: %{String.t() => String.t()}
  def kernel, do: @committed_kernel

  @doc "What the file must hold for the kernel."
  @spec expected_kernel() :: %{String.t() => String.t()}
  def expected_kernel, do: Map.new(@kernel, fn {abbrev, module} -> {abbrev, inspect(module)} end)

  @doc "What the file must hold for the suites: each suite's declared defaults."
  @spec expected() :: %{String.t() => String.t()}
  def expected do
    for suite <- @suites, {role, abbrev} <- suite.default_abbrevs(), into: %{} do
      {abbrev, inspect(Samen.Suite.Names.resource_module(suite, role))}
    end
  end

  @doc "The file's content for `expected/0` and `expected_kernel/0`."
  @spec encode() :: String.t()
  def encode, do: "{\n" <> list("abbrevs", expected()) <> ",\n" <> list("kernel", expected_kernel()) <> "\n}\n"

  defp list(name, map) do
    rows = map |> Enum.sort() |> Enum.map_join(",\n", fn {abbrev, module} -> ~s(    "#{abbrev}": "#{module}") end)
    ~s(  "#{name}": {\n) <> rows <> "\n  }"
  end

  @doc "Write the file into the source tree."
  @spec write!() :: :ok
  def write!, do: File.write!(@source, encode())
end
