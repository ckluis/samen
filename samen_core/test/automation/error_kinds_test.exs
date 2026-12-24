defmodule Samen.Automation.ErrorKindsTest do
  @moduledoc """
  A failed run stores the error kind its action answered (ADR-039 §8.1). The set of stored kinds is closed, so every kind a
  shipped action can answer has to be in it; a host's own kind is stored as `:action_failed` and stays readable in the
  outcome.
  """
  use ExUnit.Case, async: false

  alias Samen.Automation.{Action, RunRecord}
  alias SamenCore.Support.AutomationFixture.Run

  # The kinds that reach a run through a seam, so no action module names them: the mail adapters' refusals, the
  # notification engine's, the egress guard's, the two plain reasons Erlang's HTTP client answers, and the tag scope's.
  @through_seams ~w(not_configured not_implemented sink_in_production unavailable recipient_unresolved missing_send_id
                    incomplete_request ssrf_blocked https_required invalid_scheme invalid_url nxdomain
                    timeout socket_closed_remotely tag_create_failed tagging_create_failed)a

  # Answered by `undo/3` only: the run stores a failed undo as an outcome, never as its own error kind.
  @undo_only [:undo_failed]
  # Translated by the action that receives it.
  @translated [:no_automation_module]

  test "every error kind a shipped action answers is stored as itself" do
    found = for {kind, module} <- Action.registry(), name <- answered(module), do: {kind, name}
    # The scan reads what it claims to read.
    for known <- [{"notify", :notify_unwired}, {"webhook", :delivery_failed}, {"add_tag", :no_tag_surface}, {"escalate", :escalate_failed}] do
      assert known in found
    end

    unstored = for {kind, name} <- found, name not in @undo_only, RunRecord.safe_error_kind(name) != name, do: {kind, name}
    assert Enum.sort(Enum.uniq(unstored)) == []
  end

  test "every error kind an action passes on from a seam is stored as itself" do
    assert Enum.reject(@through_seams ++ @translated, &(RunRecord.safe_error_kind(&1) == &1)) == []
  end

  test "an HTTP status is stored as a failed delivery; the status stays in the outcome" do
    assert RunRecord.safe_error_kind(:http_503) == :delivery_failed
    assert RunRecord.safe_error_kind(:http_404) == :delivery_failed
    assert RunRecord.safe_error_kind(:http_strange) == :action_failed
  end

  test "a kind outside the set is stored as a failed action, and no kind stays no kind" do
    for other <- [:host_said_no, "write_failed", {:rejected, "jane@example.test"}, %{}] do
      assert RunRecord.safe_error_kind(other) == :action_failed
    end

    assert RunRecord.safe_error_kind(:write_failed) == :write_failed
    assert RunRecord.safe_error_kind(nil) == nil
  end

  test "the run's column accepts exactly the kinds that are stored as themselves" do
    accepted = Ash.Resource.Info.attribute(Run, :error_kind).constraints[:one_of]
    assert Enum.reject(accepted, &(RunRecord.safe_error_kind(&1) == &1)) == []
    assert accepted == Enum.uniq(accepted)
    for name <- @through_seams ++ [:delivery_failed, :notify_unwired], do: assert(name in accepted, "#{name}")
  end

  # The atoms a module answers in `{:error, atom}` and from its own `error_kind/1`, read from its source.
  defp answered(module) do
    ast = module.module_info(:compile)[:source] |> List.to_string() |> File.read!() |> Code.string_to_quoted!()

    {_, found} =
      Macro.prewalk(ast, [], fn
        {:defp, _, [{:error_kind, _, _}, [do: name]]} = node, acc when is_atom(name) -> {node, [name | acc]}
        {:error, name} = node, acc when is_atom(name) and name not in [nil, true, false] -> {node, [name | acc]}
        node, acc -> {node, acc}
      end)

    Enum.uniq(found)
  end
end
