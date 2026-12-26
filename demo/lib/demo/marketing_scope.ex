defmodule Demo.MarketingScope.NonPiiSetup do
  @moduledoc """
  The reviewed clearance of `mtp_from_address`, the sender address of an outreach template: the org's own mailbox, not a
  person's. Its name is an identifier's (`address`), which `schema.dict.json` never clears, so `pii_classify` asks for a
  reviewed row (`Samen.NonPii`). `ci.sh` registers it in step 1a. Idempotent.
  """

  @doc "Register the clearance. Returns `:ok` or `{:error, reason}`."
  @spec register_all() :: :ok | {:error, term()}
  def register_all do
    attrs = %{
      table_name: "mtp_template",
      column_name: "mtp_from_address",
      cleared_by: "D28-marketing-scope-author",
      reviewed_by: "D28-gate-reviewer",
      reason:
        "The sender address of an outreach template: the org's own mailbox that its mail leaves from, not the address of a " <>
          "person it writes to (a subscriber's email is vaulted).",
      subject_column: "mtp_org_id"
    }

    with {:ok, _} <- Samen.NonPii.register(attrs), do: :ok
  end
end
