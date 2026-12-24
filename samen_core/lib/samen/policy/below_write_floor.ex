defmodule Samen.Policy.BelowWriteFloor do
  @moduledoc """
  True for a create, update or destroy by an actor below the member role: the condition of the forbid-only policy
  `Samen.Transformers.SuiteWriteRights` puts first on every resource of the framework.

  `open:` names the write actions the resource leaves open on purpose (`samen do open_writes(...) end`). Reads and generic
  actions are not writes of the resource, so the check is false for them. An actor without a role is below every role. A job that
  AshOban runs is the framework's own work, not an actor's; code that writes with `authorize?: false` meets no policy at all.
  """
  use Ash.Policy.SimpleCheck

  alias Samen.Scope.Role

  @writes [:create, :update, :destroy]

  @impl true
  def describe(_opts), do: "a write by an actor below the member role"

  @impl true
  def match?(actor, %{action: %{type: type, name: name}} = context, opts) when type in @writes do
    {:ok,
     name not in Keyword.get(opts, :open, []) and not Role.at_least?(role(actor), :member) and
       AshOban.Checks.AshObanInteraction.match?(actor, context, []) != true}
  end

  def match?(_actor, _context, _opts), do: {:ok, false}

  defp role(%{role: role}), do: role
  defp role(_actor), do: nil
end
