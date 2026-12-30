defmodule Samen.Suites.RegistryCallersTest do
  @moduledoc """
  An app's domains are asked for in two ways (ADR-059 §7). `Samen.HostDomains.registry/0` is what the app HAS: export, erasure, the data
  map, the schema and the verifiers go through every row, whatever is switched off. `Samen.Suites.on_domains/0` is what the app USES. A
  file of the framework that calls the first one is in the list below, with the reason.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)

  @has %{
    "samen_core/lib/mix/tasks/samen.verify.kms_store.ex" => "checks every table with a vault",
    "samen_core/lib/mix/tasks/samen.verify.movement_continuity.ex" => "checks the ledger",
    "samen_core/lib/mix/tasks/samen.verify.suite_gates.ex" => "every resource is judged, whether its suite is on or off",
    "samen_core/lib/mix/tasks/samen.verify.tool_actor_identity.ex" => "checks every tool, also one that comes back when its suite does",
    "samen_core/lib/mix/tasks/samen.verify.vault_declared_parity.ex" => "checks every table with a vault",
    "samen_core/lib/mix/tasks/samen.verify.vault_token_binding.ex" => "checks every table with a vault",
    "samen_core/lib/samen/automation/emails.ex" => "which contacts an email of a run goes to; whether it may go is asked apart",
    "samen_core/lib/samen/catalog/synonyms.ex" => "names of tables and columns",
    "samen_core/lib/samen/data_map.ex" => "the map of the personal data an app holds",
    "samen_core/lib/samen/data_map/organization.ex" => "what an app stores for an organization: the rows of a suite that is off stay",
    "samen_core/lib/samen/delivery/stopped_address/people.ex" => "every address of a person who wants no more emails, whatever is switched off today",
    "samen_core/lib/samen/dsar/records.ex" => "the export of a person",
    "samen_core/lib/samen/erasure/completeness.ex" => "the erasure of a person",
    "samen_core/lib/samen/no_plaintext_pii/context.ex" => "checks every table",
    "samen_core/lib/samen/pii/lookup.ex" => "the table an app needs and the fingerprints of every record, whatever is switched off today",
    "samen_core/lib/samen/pii_reads/registry.ex" => "checks every resource",
    "samen_core/lib/samen/row_security/jobs.ex" => "the jobs of every trigger, whatever is switched off today",
    "samen_core/lib/samen/row_security/migration.ex" => "which table holds the organizations themselves",
    "samen_core/lib/samen/schema/v09.ex" => "whether the app has what the step is for",
    "samen_core/lib/samen/scope/api_key_reach.ex" => "what the scopes of the API keys open, whatever is switched off today",
    "samen_core/lib/samen/suite/names.ex" => "which module owns a table",
    "samen_core/lib/samen/suites.ex" => "what is on is a part of what is there",
    "samen_core/lib/samen/suites/plan.ex" => "what would stop, of what is there"
  }

  defp calls?(source), do: source |> Code.string_to_quoted!() |> Macro.prewalk(false, &{&1, &2 or call?(&1)}) |> elem(1)

  defp call?({{:., _, [{:__aliases__, _, names}, :registry]}, _, []}), do: List.last(names) == :HostDomains
  defp call?({:&, _, [{:/, _, [{{:., _, [{:__aliases__, _, names}, :registry]}, _, []}, 0]}]}), do: List.last(names) == :HostDomains
  defp call?(_other), do: false

  test "every caller is in the list, and nothing in the list has stopped calling" do
    callers = for package <- ~w(samen_core samen_web), path <- Path.wildcard("#{@root}/#{package}/lib/**/*.ex"), calls?(File.read!(path)), do: Path.relative_to(path, @root)
    assert Enum.sort(callers) == Enum.sort(Map.keys(@has))
  end

  test "CONTROL: a call is found under its short and its long name, a mention is not" do
    assert calls?("def a, do: Samen.HostDomains.registry()")
    assert calls?("def a(x \\\\ HostDomains.registry()), do: x")
    refute calls?("@doc \"`Samen.HostDomains.registry/0`\"")
    refute calls?("# Samen.HostDomains.registry()\ndef a, do: Samen.Suites.on_domains()")
  end
end
