defmodule Samen.Scopes.Approvals do
  @moduledoc """
  The table of the approval engine (`Samen.Approvals`) as a suite of the framework (`Samen.Suite`, ADR-058): one resource,
  `Samen.Scopes.Approvals.Approval`, defined by `Samen.Approvals.Blueprint`.

  It does nothing until the app lists the domain, step 2 of the framework schema (`Samen.Schema.V02`) has moved the table, and
  the engine is pointed at the resource:

      config :samen_core, :host_domains, [MyApp.Billing, Samen.Scopes.Approvals]
      config :samen_core, Samen.Approvals, approval_resource: Samen.Scopes.Approvals.Approval, repo: MyApp.Repo

  An app that has the table from an `Approval` resource of its own names it:

      config :samen_core, Samen.Scopes.Approvals, adopted_from: MyApp.Approvals, prefixes: [approval: "map"]
  """
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: Samen.Approvals.Blueprint, resources: [approval: "daa"]

  @doc false
  def default_abbrevs, do: Map.new(__samen_suite__().defaults)
end
