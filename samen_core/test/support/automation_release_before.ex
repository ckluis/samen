defmodule SamenCore.Support.AutomationReleaseBefore do
  @moduledoc """
  What the release before the step engine does with a stored workflow, kept as it was. During an upgrade both releases run
  for some seconds, and after a way back only this one does, so whatever is stored now must be read by it as the same
  actions, or refused by it.

  Frozen on purpose: it calls nothing of the library, and it does not change when the library does.
  """

  @kinds ~w(add_tag assign_owner enqueue_reminder escalate mutate_record notify send_email webhook)

  @doc "`Definition.put_pin/2` of that release: what its dispatch puts into the job of a run."
  def put_pin(args, workflow) do
    definition = %{
      "actions" => plain(workflow.actions || []),
      "conditions" => plain(workflow.conditions || []),
      "resource_key" => workflow.resource_key
    }

    Map.merge(args, %{"definition" => definition, "definition_digest" => digest(definition)})
  end

  @doc """
  What a run of it does with a stored workflow: `{:runs, actions, conditions}`, or `{:fails, :unknown_action_kind}` when it
  reaches an action it does not know. `known` are the kinds the host added.
  """
  def reads(workflow, known \\ []) do
    %{"definition" => %{"actions" => actions, "conditions" => conditions}} = put_pin(%{}, workflow)
    actions = for %{"kind" => kind} = action <- actions, kind not in [nil, ""], do: action

    if Enum.all?(actions, &(&1["kind"] in (@kinds ++ known))),
      do: {:runs, actions, conditions},
      else: {:fails, :unknown_action_kind}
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
