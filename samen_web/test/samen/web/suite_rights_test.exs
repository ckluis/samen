defmodule Samen.Web.SuiteRightsTest do
  @moduledoc """
  The list of who may do what (`samen_core/priv/suite_rights.txt`) holds for the resources mounted here, and leaves none out: what
  it names is mounted here or among samen_core's own fixtures (`Samen.SuiteWriteRightsTest`).
  """
  use ExUnit.Case, async: true

  alias Samen.Policy.Rights

  # Mounted by samen_core's fixtures only. The suites are the framework's own modules here and an app's mounts there.
  @elsewhere ~w(ApiKey Approval Attachment AuthToken Block Campaign ChatDisclosureSetting ChatMessage ChatParticipant ChatThread Company Connection ConsentEvent Credential Doc EmailEvent Enrollment Event FeatureFlag File Invitation) ++
               ~w(Lead Location LoginFailure MailMessage Media Membership Navigation Note Notification NotificationPreference Opportunity Org Page Person Pipeline Post Project Reminder) ++
               ~w(Role SearchIndex Segment Send SeoMeta Sequence Session StepSend Subscriber Suppression Tag Tagging Task Template User UserIdentity Vendor Webhook)

  test "the list says which role each action of a mounted resource needs" do
    listed = Rights.listed()
    mounted = Rights.blocks(Rights.mounted([:samen_core, :samen_web]))

    for {key, block} <- mounted do
      assert {key, block} in listed, "samen_core/priv/suite_rights.txt does not say this about #{key}:\n\n== #{key}\n#{block}\n"
    end

    # a line about a resource nobody mounts here would be held by no test
    assert for({key, _} = line <- listed, line not in mounted, do: key) == @elsewhere
  end

  test "every write open below the member role is one the resource gives a reason for" do
    open =
      for resource <- Rights.mounted([:samen_core, :samen_web]), {name, type, floor} <- Rights.table(resource), type in [:create, :update, :destroy], floor in [:any, :viewer] do
        assert is_binary(Samen.Info.open_writes(resource)[name]), "#{inspect(resource)}.#{name} is open to #{floor}"
        name
      end

    assert open != []
  end
end
