defmodule Samen.Identity.MailRecipient do
  @moduledoc """
  The address an auth mail (`Samen.Delivery.AuthMailer`) goes to, resolved by the framework.

  An auth mail names its subject by an opaque id (`Samen.Delivery.Message` is token-only); the address itself lives
  only in the vault. This module turns the id into the address at send time, through the one reveal path a send
  without a human actor has: `Samen.Api.PiiResolution` on the send plane (`%{plane: :tenant}`, the plane
  `Samen.Delivery.Rendering.render_for_send/4` resolves on), which reveals through `Samen.Vault.reveal/3` bound to
  the holding row. No other decrypt call, no grant, no plaintext column.

    * `email_verify`, `password_reset`, `account_exists`, `email_change_notice` (the subject is a credential): the credential holds only the
      keyed blind index of its address (`email_bidx`), so the address comes from the `User` rows of that credential,
      one per organization, and an address is accepted ONLY when `Samen.Auth.BlindIndex.compute/1` of it equals the credential's
      `email_bidx`. The rows are walked in order of creation, then id, one row revealed at a time, and the walk stops at
      the first row that lists such an address: that address, trimmed, is the recipient. A profile edited to another
      address therefore never receives the mail, and a later row is not decrypted when an earlier one matches. At most
      `100` rows of a credential are walked. An account none of whose profiles lists the registered address receives
      no auth mail, and each attempt leaves a warning for the operator.
    * `email_change_notice` and `email_changed_notice` tell an address about its replacement, and may be sent after it: the caller gives the address it had
      then. `email_changed_notice` goes nowhere without it.
    * `email_change` (the subject is a credential): the address its person asked for, from the one user row that holds it
      (`new_email`, `Samen.Identity.EmailChange`).
    * `invite` (the subject is an invitation): the invitation row's own vaulted address, trimmed.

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
  alias Samen.Identity.Language
  alias Samen.Observability.Failure
  alias Samen.RowSecurity

  @credential_contexts ~w(email_verify password_reset account_exists email_change_notice)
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

  def resolve(%Message{template_id: "email_change", to_subscriber_id: subject_id}, %{} = mods) when is_binary(subject_id) do
    guarded(fn -> new_address(mods, subject_id) end)
  end

  def resolve(_message, _mods), do: {:error, :recipient_unresolved}

  @doc false
  # The registered address of a credential as it is now, for a mail that may leave after it has changed (`Samen.Delivery.AuthMailer`, `:to`): a function that
  # answers what `resolve/2` answers now. A function shows its value in no log line and cannot be put into a job.
  @spec pinned(map(), String.t()) :: (-> {:ok, String.t()} | {:error, :recipient_unresolved})
  def pinned(%{} = mods, credential_id) do
    found = guarded(fn -> credential_address(mods, credential_id) end)
    fn -> found end
  end

  @doc """
  The language of an auth mail: that of the person the credential belongs to (`Samen.Identity.Language.of_person/3`), and for an invitation, whose
  receiver may be nobody the app knows, the default of the organization that invites. The app's default when `mods` does not say where to look.
  """
  @spec language(atom(), String.t() | nil, map() | nil) :: Samen.Languages.language()
  def language(:invite, invitation_id, %{invitation: invitation, user: _} = mods) when is_binary(invitation_id) do
    # one language offered: nothing to look up
    if Samen.Languages.choice?(), do: Language.of_organization(mods, invitation_org(invitation, invitation_id)), else: Samen.Languages.default()
  end

  def language(context, credential_id, %{user: _} = mods) when context != :invite and is_binary(credential_id),
    do: Language.of_person(mods, {:credential, credential_id})

  def language(_context, _subject_id, _mods), do: Samen.Languages.default()

  defp invitation_org(invitation, invitation_id) do
    RowSecurity.across("the invitation says which organization invites", fn ->
      invitation
      |> Ash.Query.filter(id == ^invitation_id)
      |> Ash.Query.select([:id, :org_id])
      # authz-scope: system read of the organization of one invitation, keyed on its id, for the language of its mail
      |> Ash.read_one!(authorize?: false)
      |> then(&(&1 && &1.org_id))
    end)
  rescue
    e ->
      Failure.report(:mail_recipient_language, nil, e)
      nil
  end

  defp guarded(fun) do
    RowSecurity.across("the address of an account, whichever organizations it is in", fn ->
      case fun.() do
        {:ok, address} when is_binary(address) -> {:ok, address}
        _ -> {:error, :recipient_unresolved}
      end
    end)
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
      # only what the walk needs: the address field is the one vault-routed value it decrypts
      |> Ash.Query.select([:id, :emails])
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.Query.limit(@max_users)
      # authz-scope: system mail recipient resolve keyed on the unique credential id (a credential has no organization;
      # one User row per organization it belongs to); an address is accepted only if it matches the credential's own
      # blind index
      |> Ash.read!(authorize?: false)
      |> first_matching_address(user, repo, bidx)
    end
  end

  defp credential_address(_mods, _credential_id), do: :error

  # The address a person asked for: one row of theirs holds it, the one the question was asked with.
  defp new_address(%{user: user, repo: repo}, credential_id) do
    user
    |> Ash.Query.filter(credential_id == ^credential_id)
    |> Ash.Query.select([:id, :new_email])
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(@max_users)
    # authz-scope: system mail recipient resolve keyed on the unique credential id, like `credential_address/2`
    |> Ash.read!(authorize?: false)
    # a vaulted column is no filter
    |> Enum.reject(&is_nil(&1.new_email))
    |> resolve_plaintext(user, repo)
    |> Enum.flat_map(&addresses(Map.get(&1, :new_email)))
    |> case do
      [address] -> {:ok, String.trim(address)}
      _ -> :error
    end
  end

  # Walks the rows in order, revealing ONE at a time, and stops at the first row that lists an address whose blind
  # index is the credential's. The rows come back with their values still masked; nothing is decrypted until a row's
  # turn. At most `@max_users` rows are walked.
  defp first_matching_address(rows, resource, repo, bidx) do
    Enum.find_value(rows, :error, fn row ->
      [row]
      |> resolve_plaintext(resource, repo)
      |> Enum.flat_map(&addresses(Map.get(&1, :emails)))
      |> Enum.find(&matches?(&1, bidx))
      |> case do
        nil -> nil
        address -> {:ok, String.trim(address)}
      end
    end)
  end

  defp credential_bidx(credential, credential_id) do
    credential
    |> Ash.Query.filter(id == ^credential_id)
    |> Ash.Query.ensure_selected([:id, :email_bidx])
    |> Ash.Query.limit(1)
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
    |> Ash.Query.select([:id, :email])
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> resolve_plaintext(invitation, repo)
    |> case do
      [%{email: email}] ->
        case addresses(email) do
          [address | _] -> {:ok, String.trim(address)}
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

  @doc false
  # A revealed composite arrives as `%Samen.Type.Emails{}` or as its JSON plaintext; anything else (a still masked
  # value, nil) holds no address.
  def addresses(%Samen.Type.Emails{entries: entries}) when is_list(entries), do: entry_addresses(entries)

  def addresses(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"entries" => entries}} when is_list(entries) -> entry_addresses(entries)
      {:ok, entries} when is_list(entries) -> entry_addresses(entries)
      _ -> []
    end
  end

  def addresses(_other), do: []

  defp entry_addresses(entries) do
    for entry <- entries, address = entry_address(entry), is_binary(address), address != "", do: address
  end

  defp entry_address(address) when is_binary(address), do: address
  defp entry_address(%{"address" => address}), do: address
  defp entry_address(%{address: address}), do: address
  defp entry_address(_), do: nil
end
