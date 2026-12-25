defmodule Samen.Kms.StoreWords do
  @moduledoc false
  # What the messages that serve every key store say about the one in use. A store kept in a folder and one kept in the database
  # are put right in different ways, so a message takes its nouns and its advice from here instead of naming a folder that may not
  # exist. An adapter without words of its own (`c:Samen.Kms.store_words/0`) is spoken of as a key directory.

  @type t :: %{
          noun: String.t(),
          backed_up: String.t(),
          check: String.t(),
          remedy: String.t(),
          copy_without_key: String.t(),
          no_other_source: String.t(),
          shred_rolls_back?: boolean()
        }

  @directory %{
    # what the store is
    noun: "key directory",
    # whose backups hold its keys
    backed_up: "the key directory",
    # what to look at first when it seems to be another database's
    check: "check SAMEN_KMS_KEY_DIR",
    # what puts right a database that is bound to another store
    remedy:
      "point SAMEN_KMS_KEY_DIR at the directory this database was bound to, or restore that directory from its backup; " <>
        "no command binds a database to another key store, except an import of its keys (after one, configure Samen.Kms.DatabaseBacked)",
    # what a database copy without the subject's key shows
    copy_without_key: "a restore brings back ciphertext, never the key",
    # what `kms.after_restore` cannot find without the earlier database or a list
    no_other_source: "the erasure of a person with no vaulted data is not in the key store and is not found",
    # whether a key destroyed in a transaction is there again when the transaction rolls back
    shred_rolls_back?: false
  }

  @doc "The words for `adapter`."
  @spec of(term()) :: t()
  def of(adapter \\ Samen.Kms.adapter()), do: if(Samen.Kms.answers?(adapter, :store_words, 0), do: Map.merge(@directory, adapter.store_words()), else: @directory)
end
