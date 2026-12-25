defmodule Samen.Automation.RunWake do
  @moduledoc false
  # The body of `Automation.Run`'s `:wake` action, which the `:step_due` scan runs each minute for every run whose time has
  # come (ADR-061 §6). `Samen.Automation.Engine.wake/1` decides and writes, each in a transaction of its own; this action
  # writes nothing itself. A run that could not be read or moved stays due and is tried again.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, run ->
      case Samen.Automation.Engine.wake(run) do
        :ok -> {:ok, run}
        {:error, reason} -> {:error, reason}
      end
    end)
  end
end
