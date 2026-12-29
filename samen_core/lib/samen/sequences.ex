defmodule Samen.Sequences do
  @moduledoc """
  Emails to the contacts of an Outreach mount (`Samen.Scopes.Outreach`).

  A workflow sends them (`Samen.Automation`, ADR-061 §9). `Samen.Sequences.Door` lets a member enroll a contact in one, and
  `Samen.Automation.EmailWorker` sends the email of each step.
  """

  @reasons [
    :mail_not_configured,
    :provider_without_headers,
    :unsubscribe_not_set_up,
    :sender_not_verified,
    :sender_invalid,
    :no_contact_resource,
    :suite_off,
    :suppression_list,
    :contact_removed,
    :no_address,
    :provider_error,
    :interrupted
  ]

  @doc "Why an email to a contact can be blocked, refused or of unknown fate."
  @spec reasons() :: [atom()]
  def reasons, do: @reasons
end
