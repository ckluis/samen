defmodule Samen.Web.WebhookPayloadWithoutJsonApiTest do
  @moduledoc """
  `Samen.Webhook.Payload` serves the fields of a resource's JSON:API `show_fields` and nothing else. In a build that does not
  compile AshJsonApi (this one: samen_core's own build has it as an optional dependency, a host that mounts no JSON:API does
  not) there is no allowlist to read, so the payload is empty: nothing is auto-published. The branch that asks whether AshJsonApi
  is loaded can only be reached in such a build, which is why the check is made here and not in samen_core.
  """
  use ExUnit.Case, async: true

  defmodule Thing do
    @moduledoc false
    use Ash.Resource, domain: nil, validate_domain_inclusion?: false, data_layer: Ash.DataLayer.Ets

    attributes do
      uuid_primary_key(:id)
      attribute(:display_name, :string, public?: true)
    end

    actions do
      defaults([:read])
    end
  end

  test "this build has no AshJsonApi, so there is no allowlist to read" do
    refute Code.ensure_loaded?(AshJsonApi.Resource.Info)
  end

  test "a resource's public fields are not published when there is no allowlist" do
    record = %{id: "rec-1", display_name: "Acme"}
    payload = Samen.Webhook.Payload.build("thing.created", Thing, record)

    assert payload["id"] == "rec-1"
    assert payload["data"] == %{}
  end
end
