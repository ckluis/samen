defmodule Samen.Scopes.Chat.OpenThread do
  @moduledoc false
  # A closed conversation takes no messages: a message is written into a conversation (created, or moved to it) only while the
  # conversation is not closed. The refusal is a sentence for the person, `message/0`. Setting the status of the conversation back to
  # `:open` lets messages in again.
  #
  # The status is read in the transaction of the write and the row is locked against a change until it ends, so a conversation that is
  # closed at the same time either is closed after the message or refuses it. `Samen.Policy.SameOrgFk` answers for a conversation that
  # does not exist.
  use Ash.Resource.Change

  @message "This conversation is closed, so it takes no new messages. Reopen it first."

  @doc "What the person is told."
  @spec message() :: String.t()
  def message, do: @message

  @doc "Is `error` this refusal?"
  @spec refused?(term()) :: boolean()
  def refused?(%Ash.Error.Invalid{errors: errors}), do: Enum.any?(errors, &(Map.get(&1, :message) == @message))
  def refused?(_error), do: false

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :thread_id) and closed?(changeset),
        do: Ash.Changeset.add_error(changeset, field: :thread_id, message: @message),
        else: changeset
    end)
  end

  defp closed?(%{resource: resource} = changeset) do
    thread = Ash.Resource.Info.relationship(resource, :thread).destination
    column = &Ash.Resource.Info.attribute(thread, &1).source
    repo = AshPostgres.DataLayer.Info.repo(thread, :mutate)
    sql = "SELECT #{column.(:status)} FROM #{AshPostgres.DataLayer.Info.table(thread)} WHERE #{column.(:id)} = $1 FOR SHARE"

    case repo.query!(sql, [Ecto.UUID.dump!(Ash.Changeset.get_attribute(changeset, :thread_id))]).rows do
      [[status]] -> status == "closed"
      [] -> false
    end
  end
end
