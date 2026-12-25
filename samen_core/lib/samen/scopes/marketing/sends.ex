defmodule Samen.Scopes.Marketing.Sends do
  @moduledoc """
  The one way a person's request becomes a `Send` row.

  A send says who was mailed, with which campaign and template, and how it ended. That is the engine's record, so no action of
  `Marketing.Send` is open to an actor: this function asks whether the person may send, and then writes the row through
  `:create_checked`, which confirms the subscriber's organization and the do-not-mail list.

  The person has at least the member role in the organization the send is for. A page that asks for more (the campaign page wants
  an admin) checks that itself.
  """

  alias Samen.Scope.Role

  @doc """
  Create the send of `attrs` (`:org_id`, `:subscriber_id`, and optional `:campaign_id` and `:template_id`) for the person of
  `scope`: `{:ok, send}`, or `{:error, error}` (an `Ash.Error.Forbidden` when the person may not send for that organization, or Marketing
  is off).
  """
  @spec create(module(), Samen.Scope.t(), map()) :: {:ok, Ash.Resource.Record.t()} | {:error, term()}
  def create(send, %Samen.Scope{actor: actor}, %{org_id: org_id} = attrs) do
    if Samen.Suites.on?(:marketing) and may_send?(actor, org_id) do
      send
      |> Ash.Changeset.for_create(:create_checked, attrs, actor: actor, authorize?: false)
      |> Ash.create()
    else
      {:error, Ash.Error.to_error_class(Ash.Error.Forbidden.exception([]))}
    end
  end

  defp may_send?(%{org_id: org_id, role: role}, for_org) when is_binary(org_id), do: org_id == to_string(for_org) and Role.at_least?(role, :member)
  defp may_send?(_actor, _for_org), do: false
end
