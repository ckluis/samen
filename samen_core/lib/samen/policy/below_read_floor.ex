defmodule Samen.Policy.BelowReadFloor do
  @moduledoc false
  # True for a read or a generic action by an actor below the role it needs: the condition of the forbid-only policy
  # `Samen.Transformers.SuiteReadRights` puts first on every resource of the framework.
  #
  # `role:` is the lowest role for the resource, `:viewer` unless it says otherwise. `reveals:` names the actions that answer for a
  # protected field: they need at least the member role, and the grant they ask for on top of it. `open:` names the actions the
  # resource leaves open on purpose (`samen do open_reads(...) end`). An actor without a role is below every role. A write is not
  # this check's question (`Samen.Policy.BelowWriteFloor`), a job that AshOban runs is the framework's own work, and code that reads
  # with `authorize?: false` meets no policy at all.
  use Ash.Policy.SimpleCheck

  alias Samen.Scope.Role

  @impl true
  def describe(opts), do: "a read by an actor below the #{Keyword.get(opts, :role, :viewer)} role, or a reveal by one below the member role"

  @impl true
  def match?(actor, %{action: %{type: type, name: name}} = context, opts) when type in [:read, :action] do
    {:ok,
     name not in Keyword.get(opts, :open, []) and not Role.at_least?(role(actor), needed(name, opts)) and
       AshOban.Checks.AshObanInteraction.match?(actor, context, []) != true}
  end

  def match?(_actor, _context, _opts), do: {:ok, false}

  defp needed(name, opts), do: if(name in Keyword.get(opts, :reveals, []), do: :member, else: Keyword.get(opts, :role, :viewer))

  defp role(%{role: role}), do: role
  defp role(_actor), do: nil
end
