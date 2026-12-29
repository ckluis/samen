defmodule SamenCore.Support.AutomationReleaseBefore do
  @moduledoc """
  The definition a job of an earlier release holds: a workflow as a list of actions, before it had steps. Such a definition stays readable,
  because the history of a run is never rewritten.

  Frozen on purpose: it calls nothing of the library, and it does not change when the library does.
  """

  @doc "`Definition.put_pin/2` of that release: what its dispatch puts into the job of a run."
  def put_pin(args, workflow) do
    definition = %{
      "actions" => plain(workflow.actions || []),
      "conditions" => plain(workflow.conditions || []),
      "resource_key" => workflow.resource_key
    }

    Map.merge(args, %{"definition" => definition, "definition_digest" => digest(definition)})
  end

  defp digest(definition), do: :crypto.hash(:sha256, canonical(definition)) |> Base.encode16(case: :lower)

  defp canonical(m) when is_map(m) do
    inner = m |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> [Jason.encode!(k), ":", canonical(v)] end) |> Enum.intersperse(",")
    ["{", inner, "}"]
  end

  defp canonical(l) when is_list(l), do: ["[", l |> Enum.map(&canonical/1) |> Enum.intersperse(","), "]"]
  defp canonical(v), do: Jason.encode!(v)

  defp plain(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  defp plain(other), do: other
end
