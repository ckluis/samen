defmodule PawChart.NonPiiSetup do
  @moduledoc """
  The reviewed clearance of `vmt_from_address`, the sender address of an outreach template: the clinic's own mailbox, not a
  person's. Its name is an identifier's (`address`), which `schema.dict.json` never clears, so `pii_classify` asks for a
  reviewed row (`Samen.NonPii`). Called from `priv/ci_bootstrap.exs`. Idempotent.
  """

  @doc "Register the clearance. Returns `:ok` or `{:error, reason}`."
  @spec register_all() :: :ok | {:error, term()}
  def register_all do
    attrs = %{
      table_name: "vmt_template",
      column_name: "vmt_from_address",
      cleared_by: "D28-marketing-scope-author",
      reviewed_by: "D28-gate-reviewer",
      reason:
        "The sender address of an outreach template: the clinic's own mailbox that its mail leaves from, not the address " <>
          "of a person it writes to (a subscriber's email is vaulted).",
      subject_column: "vmt_org_id"
    }

    with {:ok, _} <- Samen.NonPii.register(attrs), do: :ok
  end
end
