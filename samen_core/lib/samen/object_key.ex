defmodule Samen.ObjectKey do
  @moduledoc """
  The pure, host-agnostic "object-ref key" derivation (T122; ADR-009's
  derive-from-namespace rule, the SAME algorithm `Samen.Web.ObjectRef.Catalog.key_for/1`
  already documents) — a resource module's LAST TWO dotted segments, lowercased and
  underscored: `Driftwood.Support.Ticket -> "support.ticket"`, `Demo.SupportScope.Ticket
  -> "support_scope.ticket"`.

  ## Why this lives in samen_core, not samen_web

  `Samen.Web.ObjectRef.Catalog.key_for/1` is the ONLY existing implementation of this
  format, but it lives in samen_web (paired there with `resource_for/2`, the REVERSE
  direction — key -> module — which genuinely needs the host's `Samen.Web.Mount`
  namespace and therefore cannot move). The FORWARD direction (module -> key) needs no
  such context; it is a pure string transform. `Samen.Automation.Actions.AddTag`
  (T122, samen_core) needs to derive this SAME key when anchoring a `Tagging` row
  written by the automation engine, so a Tag attached via a workflow and a Tag attached
  via the samen_web UI (`Samen.Web.Tags.attach/5`) land on IDENTICAL `subject_key`
  values and are queryable back through the SAME read helpers. Since samen_web depends
  on samen_core and never the reverse (house CLAUDE.md), the shared algorithm has to
  live here; `Catalog.key_for/1` now delegates to this module instead of carrying its
  own copy, so there is exactly ONE implementation, not two that could drift.
  """

  alias Samen.Suite.Names

  @doc """
  The dotted, lowercased ref-key for a resource module — its last two module segments,
  underscored and joined by `.` (`Demo.Crm.Person -> "crm.person"`,
  `Demo.SupportScope.Ticket -> "support_scope.ticket"`).

  A resource the app moved into a suite of the framework (ADR-058) keeps the key of its former module: rows hold that key. Of a suite
  the app had twice it is the key of the set whose tables stayed; `same/1` is what a reader asks for.
  """
  @spec key_for(module()) :: String.t()
  def key_for(resource) when is_atom(resource) do
    case Names.names_of(resource) do
      [_current, former | _] -> key(former)
      [current] -> key(current)
    end
  end

  @doc """
  Every key under which rows about the resource of `key` may be filed, `key` first. More than one for a resource of a suite the app
  adopted: the operator's desk filed its tickets under `operator.ticket`, and an organisation's under `support.ticket`. A stored key is
  never rewritten, so a reader looks for all of them, and a writer uses `key_for/1`.
  """
  @spec same(String.t()) :: [String.t()]
  def same(key) when is_binary(key) do
    found =
      for suite <- Names.suites(), role <- Map.keys(suite.__samen_suite__().prefixes),
          keys = suite |> Names.resource_module(role) |> Names.names_of() |> Enum.map(&key/1), key in keys, do: keys

    [key | List.flatten(found)] |> Enum.uniq()
  end

  defp key(name), do: name |> String.split(".") |> Enum.take(-2) |> Enum.map_join(".", &Macro.underscore/1)
end
