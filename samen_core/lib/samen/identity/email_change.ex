defmodule Samen.Identity.EmailChange do
  @moduledoc """
  A signed-in person changes the address they sign in with. `ask/3` stores the new address and mints a link to it,
  `confirm/2` makes the change when the holder of that mailbox answers.

  ## Asking

  `ask/3` is the change of a `Samen.Identity.Reauth` run: the person has just proved again that it is them, and the
  credential's row is locked. The new address goes into the vaulted `new_email` of the person's user row (the oldest one that is an active
  member somewhere), an earlier question of theirs ends, and an `:email_change` token is minted for the new address (24 hours, once).
  Nothing about signing in changes.

  After the commit the caller calls `asked/3`: the link goes to the new address, a notice to the current one, and the audit row
  `identity.auth.email_change_requested` is written. The address of the notice is read when the question is asked and kept for the mail that is being sent, so
  a mail that leaves late still reaches it. It is in the memory of that send only, in no job and no row.

  An address that an account already has gets the "you already have an account" mail instead, and no link. The person who asks is
  answered the same either way, so the page tells nobody which addresses have an account.

  ## Confirming

  One transaction under the credential's claim lock. The token is used; the credential gets the blind index of the new address; in every user row
  that lists the current address the new one takes its place, and the row that held the question lists it in any case; the question is
  emptied; and every other link or code that was mailed to the account ends. The sessions stay. A refusal changes nothing.

  After it a second notice goes to the address that was replaced.

  A new password, by a change or by a reset, ends a question that is open (`Samen.Identity.PasswordChange`, `Samen.Identity.Reset`): it
  is what the holder of the current address does when it was not them.
  """

  use Gettext, backend: Samen.Gettext

  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Auth.{BlindIndex, OrgActor, TokenConsume, TokenMint}
  alias Samen.Delivery.AuthMailer
  alias Samen.Identity.{Confirm, MailRecipient}
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity.{Audit, Notify}
  alias Samen.Type.Emails

  @ttl_seconds 86_400
  # everything a mail to the former address may hold
  @mailed [:email_change, :email_verify, :confirm_code, :password_reset]

  @type mods :: %{
          required(:credential) => module(),
          required(:user) => module(),
          required(:membership) => module(),
          required(:auth_token) => module(),
          required(:repo) => module(),
          optional(atom()) => any()
        }
  @typedoc "What `ask/3` did, for `asked/3`: a link was minted, or the address has an account."
  @opaque question :: {:link, String.t()} | {:has_account, String.t()}

  @doc "How long the link to the new address works, in seconds."
  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds, do: @ttl_seconds

  @doc """
  Store `address` as the new address of the locked `credential` and mint the link. Call it as the change of `Samen.Identity.Reauth.run/4`.
  `{:error, :invalid_address}`, `{:error, :same_address}`, or `{:error, :no_profile}` for a person who is a member nowhere.
  """
  @spec ask(mods(), map(), String.t()) :: {:ok, question()} | {:error, term()}
  def ask(mods, %{id: credential_id}, address) when is_binary(address) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      address = String.trim(address)

      with :ok <- plausible(address),
           {:ok, bidx} <- BlindIndex.compute(address),
           current = index_of(mods, credential_id),
           :ok <- if(current == bidx, do: {:error, :same_address}, else: :ok),
           rows = user_rows(mods, credential_id),
           {:ok, holder} <- holder(mods, rows),
           :ok <- empty(rows),
           {:ok, _} <- TokenConsume.revoke_all_unused(mods.auth_token, credential_id, [:email_change]) do
        case holder_of(mods, bidx) do
          nil ->
            with {:ok, _row} <- write(holder, %{new_email: one(address)}),
                 {:ok, _token, raw} <- TokenMint.mint(mods.auth_token, credential_id, :email_change, bidx, @ttl_seconds) do
              {:ok, {:link, raw}}
            end

          other_id ->
            {:ok, {:has_account, other_id}}
        end
      end
    end)
  end

  @doc """
  What follows the commit of `ask/3`: the two mails and the audit row. `opts[:exists_mail?]`, a function without arguments, says whether the
  mail to an address that has an account may go out (the web layer limits it per address).
  """
  @spec asked(mods(), String.t(), question(), keyword()) :: :ok
  def asked(mods, credential_id, question, opts \\ []) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      Audit.auth_event(mods.repo, event: "auth.email_change_requested", subject_id: credential_id, actor_id: credential_id)

      # the notice first: its address is read here, and once the link is used that is the new one
      AuthMailer.dispatch_later(:email_change_notice, credential_id: credential_id, mods: mods, to: MailRecipient.pinned(mods, credential_id))

      case question do
        {:link, raw} -> AuthMailer.dispatch_later(:email_change, credential_id: credential_id, raw_token: raw, mods: mods)
        {:has_account, other_id} -> if Keyword.get(opts, :exists_mail?, fn -> true end).(), do: AuthMailer.dispatch_later(:account_exists, credential_id: other_id, mods: mods)
      end

      :ok
    end)
  end

  @doc "Is the link with `raw_token` still good? Reads only."
  @spec open?(mods(), String.t()) :: boolean()
  def open?(mods, raw_token) when is_binary(raw_token), do: TokenConsume.live_rows(mods.auth_token, :email_change, {:digest, TokenMint.digest(raw_token)}) != []

  @doc """
  Change the address, for the holder of the link. `{:error, :invalid_token}` for a link that is unknown, used, too old or ended, and
  `{:error, :address_taken}` when the address got an account since.
  """
  @spec confirm(mods(), String.t()) :: {:ok, String.t()} | {:error, :invalid_token | :address_taken | term()}
  def confirm(mods, raw_token) when is_binary(raw_token) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      digest = TokenMint.digest(raw_token)

      with [%{credential_id: credential_id}] <- TokenConsume.live_rows(mods.auth_token, :email_change, {:digest, digest}),
           {:ok, replaced} <- in_transaction(mods, fn -> change(mods, credential_id, digest) end) do
        Audit.auth_event(mods.repo, event: "auth.email_changed", subject_id: credential_id, actor_id: credential_id)

        Notify.notify_credential(mods.user, credential_id, "email_changed", fn ->
          gettext("The address you sign in with was changed. If this wasn't you, contact support immediately.")
        end)

        AuthMailer.dispatch_later(:email_changed_notice, credential_id: credential_id, mods: mods, to: replaced)

        {:ok, credential_id}
      else
        [] -> {:error, :invalid_token}
        # the unique index says it when an account got the address since `change/3` looked
        {:error, reason} -> {:error, if(at_the_index?(reason), do: :address_taken, else: reason)}
      end
    end)
  end

  # A write the unique index on the address refused, however the data layer names it.
  defp at_the_index?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &at_the_index?/1)
  defp at_the_index?(%{field: :email_bidx}), do: true
  defp at_the_index?(%{error: text}) when is_binary(text), do: text =~ "unique_constraint" and text =~ "email_bidx"
  defp at_the_index?(_reason), do: false

  defp change(mods, credential_id, digest) do
    with {:ok, credential} <- Confirm.lock_claim(mods, credential_id),
         {:ok, %{sent_to_bidx: bidx}} <- consume(mods, digest),
         former = index_of(mods, credential_id),
         replaced = MailRecipient.pinned(mods, credential_id),
         rows = user_rows(mods, credential_id),
         {:ok, holder, address} <- question(mods, rows, bidx),
         nil <- holder_of(mods, bidx),
         {:ok, _} <- write_index(credential, bidx),
         :ok <- each(rows, &replace(mods, &1, former, address, &1.id == holder.id)),
         {:ok, _} <- TokenConsume.revoke_all_unused(mods.auth_token, credential_id, @mailed) do
      {:ok, replaced}
    else
      other_id when is_binary(other_id) -> {:error, :address_taken}
      {:error, reason} -> {:error, reason}
    end
  end

  defp consume(mods, digest) do
    case TokenConsume.consume_once(mods.auth_token, digest, :email_change) do
      {:ok, row} -> {:ok, row}
      :error -> {:error, :invalid_token}
    end
  end

  # The row that holds the question the link was minted for, and its address.
  defp question(mods, rows, bidx) do
    Enum.find_value(rows, {:error, :invalid_token}, fn row ->
      case Enum.find(addresses(mods, row, :new_email), &(index(&1) == bidx)) do
        nil -> nil
        address -> {:ok, row, address}
      end
    end)
  end

  defp write_index(credential, bidx) do
    credential
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
    |> Ash.Changeset.force_change_attribute(:verified_at, credential.verified_at || DateTime.utc_now() |> DateTime.truncate(:second))
    |> Ash.update()
  end

  # A profile may list more addresses than the one its person signs in with: those stay, and so does a profile that does not list it.
  defp replace(mods, row, former, address, holder?) do
    with {:ok, entries} <- entries(mods, row) do
      listed? = Enum.any?(entries, &(index(&1.address) == former))

      cond do
        listed? -> write(row, %{emails: %Emails{entries: Enum.map(entries, &if(index(&1.address) == former, do: %{&1 | address: address}, else: &1))}, new_email: nil})
        holder? -> write(row, %{emails: %Emails{entries: one(address).entries ++ entries}, new_email: nil})
        true -> {:ok, row}
      end
    end
  end

  # -- reads and writes ---------------------------------------------------------

  defp in_transaction(mods, fun) do
    mods.repo.transaction(fn ->
      case fun.() do
        {:ok, done} -> done
        {:error, reason} -> mods.repo.rollback(reason)
      end
    end)
  end

  defp user_rows(mods, credential_id) do
    mods.user
    |> Ash.Query.filter(credential_id == ^credential_id)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.ensure_selected([:id, :org_id, :emails, :new_email])
    # authz-scope: the user rows of the one credential whose person acts, one per organization
    |> Ash.read!(authorize?: false)
  end

  defp holder(mods, rows) do
    Enum.find_value(rows, {:error, :no_profile}, fn row ->
      case OrgActor.active_membership(mods.membership, row.id, row.org_id) do
        {:ok, _membership} -> {:ok, row}
        :none -> nil
        {:error, _reason} -> {:error, :unavailable}
      end
    end)
  end

  defp empty(rows), do: rows |> Enum.reject(&is_nil(&1.new_email)) |> each(&write(&1, %{new_email: nil}))

  defp write(row, attrs), do: row |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attributes(attrs) |> Ash.update()

  defp each(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp index_of(mods, credential_id) do
    [%{email_bidx: bidx}] =
      mods.credential
      |> Ash.Query.filter(id == ^credential_id)
      |> Ash.Query.select([:id, :email_bidx])
      # authz-scope: the one credential whose person acts, locked by the caller
      |> Ash.read!(authorize?: false)

    bidx
  end

  defp holder_of(mods, bidx) do
    mods.credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.select([:id])
    # authz-scope: whether an address has an account; the unique index makes it one row, and the answer reaches no page
    |> Ash.read_one!(authorize?: false)
    |> then(&(&1 && &1.id))
  end

  defp addresses(mods, row, field), do: mods |> revealed(row, field) |> MailRecipient.addresses()

  defp revealed(_mods, row, field) when is_nil(:erlang.map_get(field, row)), do: nil

  defp revealed(mods, row, field) do
    [resolved] = PiiResolution.resolve([row], mods.user, %{plane: :tenant}, repo: mods.repo)
    Map.get(resolved, field)
  end

  # The entries of a profile with their labels. A list that cannot be read is an error: it would be written back without what it holds.
  defp entries(_mods, %{emails: nil}), do: {:ok, []}

  defp entries(mods, row) do
    with json when is_binary(json) <- revealed(mods, row, :emails),
         {:ok, stored} <- Jason.decode(json),
         {:ok, %Emails{entries: entries}} <- stored |> labelled() |> Emails.cast_input([]) do
      {:ok, entries}
    else
      %Emails{entries: entries} -> {:ok, entries}
      _ -> {:error, :unavailable}
    end
  end

  # A profile is stored as `{"entries": […]}` or as a bare list, and an entry of a list may be the address alone.
  defp labelled(%{"entries" => entries}), do: labelled(entries)
  defp labelled(entries) when is_list(entries), do: Enum.map(entries, &if(is_binary(&1), do: %{label: nil, address: &1}, else: &1))
  defp labelled(other), do: other

  defp index(address) do
    case is_binary(address) && BlindIndex.compute(address) do
      {:ok, bidx} -> bidx
      _ -> nil
    end
  end

  defp one(address), do: %Emails{entries: [%{label: "primary", address: address}]}

  defp plausible(address),
    do: if(byte_size(address) <= 254 and Regex.match?(~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/, address), do: :ok, else: {:error, :invalid_address})
end
