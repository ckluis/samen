defmodule Samen.Scopes.Chat.StatusAudit do
  @moduledoc false
  # Closing and reopening a conversation is a record in the audit chain, as archiving it is: `conversation_closed` or
  # `conversation_reopened`, with the id of the conversation and of the person, written in the transaction of the change
  # (`Samen.Archival.Audit`). A record that cannot be written refuses the change. Every action that sets the status goes through here; one
  # that leaves the status as it was records nothing.
  use Ash.Resource.Change

  @events %{closed: "conversation_closed", open: "conversation_reopened"}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, thread ->
      if Ash.Changeset.changing_attribute?(changeset, :status) do
        with :ok <- Samen.Archival.Audit.write(changeset, thread, @events[thread.status]), do: {:ok, thread}
      else
        {:ok, thread}
      end
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
