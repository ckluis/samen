defmodule Samen.Identity.MailRecipient do
  @moduledoc """
  The address an auth mail (`Samen.Delivery.AuthMailer`) goes to, resolved by the framework.

  An auth mail names its subject by an opaque id (`Samen.Delivery.Message` is token-only); the address itself lives
  only in the vault. This module turns the id into the address at send time, through the one reveal path a send
  without a human actor has: `Samen.Api.PiiResolution` on the send plane (`%{plane: :tenant}`, the plane
  `Samen.Delivery.Rendering.render_for_send/4` resolves on), which reveals through `Samen.Vault.reveal/3` bound to
  the holding row. No other decrypt call, no grant, no plaintext column.

    * `email_verify`, `password_reset`, `account_exists` (the subject is a credential): the credential holds only the
      keyed blind index of its address (`email_bidx`), so the address comes from the `User` rows of that credential,
      one per organization, and is accepted ONLY when `Samen.Auth.BlindIndex.compute/1` of it equals the credential's
      `email_bidx`. An address edited on a profile therefore never receives the mail, and the answer does not depend
      on which row is read first (of several equal-index spellings the least is taken).
    * `invite` (the subject is an invitation): the invitation row's own vaulted address.

  `{:error, :recipient_unresolved}` whenever no address qualifies (no row, no match, a shredded subject, the modules
  of the app not given, a failed read); nothing is sent then. The address is returned to the adapter that calls the
  resolver and is never logged, put on a message or stored; a failure is reported by operation and exception module
  only (`Samen.Observability.Failure`).

  `mods` is the map of identity modules the identity flows already carry: `:credential`, `:user`, `:invitation` and
  `:repo`; a key the context does not use may be absent. A module or repo that cannot be read through (a `nil`, a
  module that is not a resource) makes the read raise, which is reported and answers `{:error, :recipient_unresolved}`;
  a missing repo reveals nothing (the value stays masked), so no address qualifies.
  """

  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Auth.BlindIndex
  alias Samen.Delivery.Message
  alias Samen.Observability.Failure

  @credential_contexts ~w(email_verify password_reset account_exists)
  @max_users 100

  @doc """
  The address `message` goes to, or `{:error, :recipient_unresolved}`. The context is the message's `template_id`
  (the `Samen.Delivery.AuthMailer` context name) and the subject its `to_subscriber_id`.
  """
  @spec resolve(Message.t(), map() | nil) :: {:ok, String.t()} | {:error, :recipient_unresolved}
  def resolve(%Message{template_id: context, to_subscriber_id: subject_id}, %{} = mods)
      when context in @credential_contexts and is_binary(subject_id) do
    guarded(fn -> credential_address(mods, subject_id) end)
  end

  def resolve(%Message{template_id: "invite", to_subscriber_id: subject_id}, %{} = mods) when is_binary(subject_id) do
    guarded(fn -> invitation_address(mods, subject_id) end)
  end

  def resolve(_message, _mods), do: {:error, :recipient_unresolved}

  defp guarded(fun) do
    case fun.() do
      {:ok, address} when is_binary(address) -> {:ok, address}
      _ -> {:error, :recipient_unresolved}
    end
  rescue
    e ->
      Failure.report(:mail_recipient_resolve, nil, e)
      {:error, :recipient_unresolved}
  end

  # -- a credential's registered address -------------------------------------------------------------------------

  defp credential_address(%{credential: credential, user: user, repo: repo}, credential_id) do
    with {:ok, bidx} <- credential_bidx(credential, credential_id) do
      user
      |> Ash.Query.filter(credential_id == ^credential_id)
      |> Ash.Query.ensure_selected([:id, :org_id, :credential_id, :emails])
      |> Ash.Query.limit(@max_users)
      # authz-scope: system mail recipient resolve keyed on the unique credential id (one User row per org of that
      # credential); the address is accepted only if it matches the credential's own blind index
      |> Ash.read!(authorize?: false)
      |> resolve_plaintext(user, repo)
      |> Enum.flat_map(&addresses(Map.get(&1, :emails)))
      |> Enum.filter(&matches?(&1, bidx))
      |> case do
        [] -> :error
        matching -> {:ok, Enum.min(matching)}
      end
    end
  end

  defp credential_address(_mods, _credential_id), do: :error

  defp credential_bidx(credential, credential_id) do
    credential
    |> Ash.Query.filter(id == ^credential_id)
    |> Ash.Query.ensure_selected([:id, :email_bidx])
    |> Ash.Query.limit(1)
    # authz-scope: system mail recipient resolve keyed on the credential's primary key (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [%{email_bidx: bidx}] when is_binary(bidx) -> {:ok, bidx}
      _ -> :error
    end
  end

  defp matches?(address, bidx) do
    case BlindIndex.compute(address) do
      {:ok, ^bidx} -> true
      _ -> false
    end
  end

  # -- an invitation's own address -------------------------------------------------------------------------------

  defp invitation_address(%{invitation: invitation, repo: repo}, invitation_id) do
    invitation
    |> Ash.Query.filter(id == ^invitation_id)
    |> Ash.Query.ensure_selected([:id, :org_id, :email])
    |> Ash.Query.limit(1)
    # authz-scope: system mail recipient resolve keyed on the invitation's primary key (<=1 row)
    |> Ash.read!(authorize?: false)
    |> resolve_plaintext(invitation, repo)
    |> case do
      [%{email: email}] ->
        case addresses(email) do
          [address | _] -> {:ok, address}
          [] -> :error
        end

      _ ->
        :error
    end
  end

  defp invitation_address(_mods, _invitation_id), do: :error

  # -- the send-plane reveal -------------------------------------------------------------------------------------

  defp resolve_plaintext([], _resource, _repo), do: []

  defp resolve_plaintext(records, resource, repo),
    do: PiiResolution.resolve(records, resource, %{plane: :tenant}, repo: repo)

  # A revealed composite arrives as `%Samen.Type.Emails{}` or as its JSON plaintext; anything else (a still masked
  # value, nil) holds no address.
  defp addresses(%Samen.Type.Emails{entries: entries}) when is_list(entries), do: entry_addresses(entries)

  defp addresses(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"entries" => entries}} when is_list(entries) -> entry_addresses(entries)
      {:ok, entries} when is_list(entries) -> entry_addresses(entries)
      _ -> []
    end
  end

  defp addresses(_other), do: []

  defp entry_addresses(entries) do
    for entry <- entries, address = entry_address(entry), is_binary(address), address != "", do: address
  end

  defp entry_address(address) when is_binary(address), do: address
  defp entry_address(%{"address" => address}), do: address
  defp entry_address(%{address: address}), do: address
  defp entry_address(_), do: nil
end
