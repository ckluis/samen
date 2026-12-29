# MUTATION_OWNS: samen_core/lib/samen/identity/mail_recipient.ex
defmodule Samen.Web.Auth.MailRecipientTest do
  @moduledoc """
  The address an auth mail goes to (`Samen.Identity.MailRecipient`), over the real identity resources:

    * the registered address of a credential, revealed from the vault and accepted only when its blind index is the
      credential's own;
    * an address edited on a profile is never the recipient, whichever of a credential's rows was edited and
      whichever row is read first;
    * an invitation's own address, not another invitation's;
    * nothing resolves without the modules of the app, for an unknown subject, or for an unmatched address;
    * `Samen.Delivery.AuthMailer` reaches a provider with the resolved address and logs ids only.
  """
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  alias Samen.Delivery.{AuthMailer, Message}
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Identity.{Invite, MailRecipient}
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SpineAccounts

  setup do
    prev = for k <- [:delivery_provider, :delivery_env], do: {k, Application.get_env(:samen_core, k)}
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    prev_mkt = Application.get_env(:samen_core, Samen.Scopes.Marketing.SendWorker)
    prev_chokepoint = Application.get_env(:samen_core, Samen.Delivery.Chokepoint)
    prev_level = Logger.level()

    # accounts and invitations are made with the local sink; a test that needs another provider switches after them
    Application.put_env(:samen_core, :delivery_env, :test)
    Application.put_env(:samen_core, EmailWorker, adapter: Samen.Delivery.LocalSink)
    Application.delete_env(:samen_core, Samen.Scopes.Marketing.SendWorker)
    Application.delete_env(:samen_core, :delivery_provider)
    Logger.configure(level: :debug)

    on_exit(fn ->
      Logger.configure(level: prev_level)
      for {k, v} <- prev, do: restore(k, v)
      restore(EmailWorker, prev_worker)
      restore(Samen.Scopes.Marketing.SendWorker, prev_mkt)
      restore(Samen.Delivery.Chokepoint, prev_chokepoint)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, val), do: Application.put_env(:samen_core, key, val)

  defp use_provider!(provider) do
    Application.delete_env(:samen_core, EmailWorker)
    Application.put_env(:samen_core, :delivery_env, :prod)
    Application.put_env(:samen_core, :delivery_provider, provider)
  end

  defmodule Recorder do
    @moduledoc false
    use Samen.Delivery.Provider
    @impl true
    def configured?(config), do: is_pid(Map.get(config, :notify))
    @impl true
    def deliver(%Samen.Delivery.Message{} = message, config) do
      send(config.notify, {:recorded_delivery, message, config})
      {:ok, %{provider_message_id: "rec-#{message.send_id}"}}
    end
  end

  defp mods,
    do: %{credential: Identity.Credential, user: Identity.User, invitation: Identity.Invitation, repo: Samen.WebTest.Repo}

  defp message(context, subject_id),
    do: %Message{send_id: Ecto.UUID.generate(), org_id: nil, to_subscriber_id: subject_id, template_id: to_string(context)}

  defp users_of(credential_id) do
    Identity.User
    |> Ash.Query.filter(credential_id == ^credential_id)
    |> Ash.Query.ensure_selected([:id, :org_id, :credential_id, :emails])
    |> Ash.Query.sort(id: :asc)
    |> Ash.read!(authorize?: false)
  end

  # the rows of a credential in the order the resolver walks them: creation instant, then id
  defp users_in_order(credential_id) do
    Identity.User
    |> Ash.Query.filter(credential_id == ^credential_id)
    |> Ash.Query.ensure_selected([:id, :org_id, :credential_id, :emails, :inserted_at])
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read!(authorize?: false)
  end

  # how many vault tokens were looked up while `fun` ran (each revealed row costs one token, however the reads are batched)
  defp count_vault_reads(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:samen, :web_test, :repo, :query],
      fn _event, _measurements, %{query: query, params: params}, _config ->
        if query =~ "pii_vault" and query =~ "token" do
          for list <- params, is_list(list), _token <- list, do: send(me, {:vault_read, id})
        end
      end,
      nil
    )

    try do
      result = fun.()
      {result, drain(id, 0)}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(id, n) do
    receive do
      {:vault_read, ^id} -> drain(id, n + 1)
    after
      0 -> n
    end
  end

  defp set_profile_email!(user, address) do
    user
    |> Ash.Changeset.for_update(:update, %{emails: [%{label: "primary", address: address}]}, authorize?: false)
    |> Ash.update!(authorize?: false)
  end

  defp two_org_account do
    host = SpineAccounts.register!()
    account = SpineAccounts.register!()
    SpineAccounts.also_accept_into!(host, account, :member)
    assert [_, _] = users = users_of(account.credential.id)
    # both rows of the credential hold the registered address (the row an invitation created holds none until it is set)
    for user <- users, do: set_profile_email!(user, account.email)
    account
  end

  describe "the address a person asked for" do
    # as `Samen.Identity.EmailChange` stores it: in one row of theirs
    defp asks_for!(account, address) do
      [user | _] = users_in_order(account.credential.id)
      asked = %Samen.Type.Emails{entries: [%{label: "primary", address: address}]}
      user |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:new_email, asked) |> Ash.update!(authorize?: false)
      account
    end

    test "it is the one of the person whose mail it is, although somebody else asked too, and never the registered one" do
      [first, second] = for name <- ~w(first second), do: SpineAccounts.register!() |> asks_for!("new-#{name}@example.test")

      assert MailRecipient.resolve(message(:email_change, first.credential.id), mods()) == {:ok, "new-first@example.test"}
      assert MailRecipient.resolve(message(:email_change, second.credential.id), mods()) == {:ok, "new-second@example.test"}

      # who asked for nothing has none, although others did
      third = SpineAccounts.register!()
      assert MailRecipient.resolve(message(:email_change, third.credential.id), mods()) == {:error, :recipient_unresolved}
      # CONTROL: the notice goes to the registered address
      assert MailRecipient.resolve(message(:email_change_notice, first.credential.id), mods()) == {:ok, first.email}
    end
  end

  describe "a credential's registered address" do
    for context <- [:email_verify, :password_reset, :account_exists] do
      test "#{context} resolves to the address the person registered with" do
        account = SpineAccounts.register!()

        assert {:ok, address} = MailRecipient.resolve(message(unquote(context), account.credential.id), mods())
        assert address == account.email
      end
    end

    test "a pinned address stays the one of the moment it was taken; the notice of a change that is done has no other" do
      account = SpineAccounts.register!()
      pinned = MailRecipient.pinned(mods(), account.credential.id)
      [user] = users_of(account.credential.id)
      set_profile_email!(user, "changed-#{System.unique_integer([:positive])}@example.test")

      assert pinned.() == {:ok, account.email}
      assert {:error, :recipient_unresolved} = MailRecipient.pinned(mods(), account.credential.id).()
      assert {:error, :recipient_unresolved} = MailRecipient.pinned(%{}, account.credential.id).()
      refute inspect(pinned) =~ account.email
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_changed_notice, SpineAccounts.register!().credential.id), mods())
    end

    test "a profile email that was edited is never the recipient" do
      account = SpineAccounts.register!()
      [user] = users_of(account.credential.id)
      set_profile_email!(user, "changed-#{System.unique_integer([:positive])}@example.test")

      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:password_reset, account.credential.id), mods())
    end

    test "with one of two rows edited, the registered address still resolves, whichever row was edited" do
      for edit <- [:first, :last] do
        account = two_org_account()
        users = users_in_order(account.credential.id)
        target = if edit == :first, do: List.first(users), else: List.last(users)
        set_profile_email!(target, "elsewhere-#{System.unique_integer([:positive])}@example.test")

        assert {:ok, address} = MailRecipient.resolve(message(:email_verify, account.credential.id), mods())
        assert address == account.email
      end
    end

    test "with every row edited nothing resolves" do
      account = two_org_account()
      for user <- users_of(account.credential.id), do: set_profile_email!(user, "x-#{System.unique_integer([:positive])}@example.test")

      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), mods())
    end

    test "a profile that lists the registered address padded with whitespace resolves to the trimmed address" do
      account = SpineAccounts.register!()
      [user] = users_of(account.credential.id)
      set_profile_email!(user, "  " <> account.email <> " \n")

      assert {:ok, address} = MailRecipient.resolve(message(:email_verify, account.credential.id), mods())
      assert address == account.email
    end

    test "the first profile that matches wins; a later row holding another spelling is never the answer and is never decrypted" do
      account = two_org_account()
      [first, second] = users_in_order(account.credential.id)
      set_profile_email!(first, account.email)
      set_profile_email!(second, "  " <> String.upcase(account.email) <> " ")

      {result, vault_reads} = count_vault_reads(fn -> MailRecipient.resolve(message(:email_verify, account.credential.id), mods()) end)

      assert result == {:ok, account.email}
      assert vault_reads == 1, "one row was revealed, #{vault_reads} tokens were looked up"
    end

    test "only the address is decrypted: a profile with a full name set costs the same one vault lookup" do
      account = SpineAccounts.register!()
      [user] = users_in_order(account.credential.id)

      user
      |> Ash.Changeset.for_update(:update, %{full_name: %Samen.Type.FullName{first: "Ada", last: "Lovelace"}}, authorize?: false)
      |> Ash.update!(authorize?: false)

      {result, vault_reads} = count_vault_reads(fn -> MailRecipient.resolve(message(:email_verify, account.credential.id), mods()) end)

      assert result == {:ok, account.email}
      assert vault_reads == 1, "#{vault_reads} tokens were looked up, only the address is needed"
    end

    test "the walk goes in order of creation then id: when the first row does not list the address the next one is revealed" do
      account = two_org_account()
      [first, second] = users_in_order(account.credential.id)
      set_profile_email!(first, "else-#{System.unique_integer([:positive])}@example.test")
      set_profile_email!(second, "  " <> String.upcase(account.email) <> " ")

      {result, vault_reads} = count_vault_reads(fn -> MailRecipient.resolve(message(:email_verify, account.credential.id), mods()) end)

      assert result == {:ok, String.upcase(account.email)}
      assert vault_reads == 2
    end

    test "the address of another credential is never returned for this one" do
      one = SpineAccounts.register!()
      two = SpineAccounts.register!()
      [user_two] = users_of(two.credential.id)
      # a row of credential two carries credential one's address; credential two's own index does not match it
      set_profile_email!(user_two, one.email)

      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, two.credential.id), mods())
      assert {:ok, address} = MailRecipient.resolve(message(:email_verify, one.credential.id), mods())
      assert address == one.email
    end

    test "an unknown credential, a credential without rows, missing modules and a foreign context resolve nothing" do
      account = SpineAccounts.register!()

      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, Ecto.UUID.generate()), mods())
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), nil)
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), %{})
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), Map.delete(mods(), :user))
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), Map.delete(mods(), :repo))
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:digest, account.credential.id), mods())
      # a repo that is nil reveals nothing, a user module that is nil cannot be read: both answer unresolved
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), %{mods() | repo: nil})
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), %{mods() | user: nil})

      for user <- users_of(account.credential.id) do
        user_id = user.id
        Identity.Membership |> Ash.Query.filter(user_id == ^user_id) |> Ash.read!(authorize?: false) |> Enum.each(&Ash.destroy!(&1, authorize?: false))
        Ash.destroy!(user, authorize?: false)
      end

      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), mods())
    end

    test "a failed read resolves nothing instead of raising, and reports the operation by name" do
      account = SpineAccounts.register!()
      broken = %{mods() | user: Samen.WebTest.NoSuchResource}

      log =
        capture_log(fn ->
          assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:email_verify, account.credential.id), broken)
        end)

      assert log =~ "mail_recipient_resolve"
      refute log =~ account.email
    end
  end

  describe "an invitation's address" do
    defp invite!(email, host \\ SpineAccounts.register!()) do
      scope = %Samen.Scope{
        actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
      }

      {:ok, invitation, _raw} = Invite.create(%{invitation: Identity.Invitation, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, repo: Samen.WebTest.Repo}, scope, %{email: email, role: :member})
      invitation
    end

    test "is the invitation row's own vaulted address, not another row's" do
      first = invite!("first-#{System.unique_integer([:positive])}@example.test")
      second = invite!("second-#{System.unique_integer([:positive])}@example.test")

      assert {:ok, first_address} = MailRecipient.resolve(message(:invite, first.id), mods())
      assert {:ok, second_address} = MailRecipient.resolve(message(:invite, second.id), mods())
      assert first_address =~ "first-"
      assert second_address =~ "second-"
    end

    test "a padded address on the invitation resolves trimmed" do
      invitation = invite!("  padded-#{System.unique_integer([:positive])}@example.test \n")

      assert {:ok, address} = MailRecipient.resolve(message(:invite, invitation.id), mods())
      assert address == String.trim(address)
      assert address =~ "padded-"
    end

    test "an unknown invitation or missing modules resolve nothing" do
      invitation = invite!("third-#{System.unique_integer([:positive])}@example.test")

      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:invite, Ecto.UUID.generate()), mods())
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:invite, invitation.id), %{})
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message(:invite, invitation.id), Map.delete(mods(), :invitation))
    end
  end

  describe "the language of an auth mail" do
    setup do
      before = Application.get_env(:samen_core, Samen.Languages)
      Application.put_env(:samen_core, Samen.Languages, offered: ["en", "nl"])
      on_exit(fn -> restore(Samen.Languages, before) end)
    end

    test "is the one the person chose; the id of a credential is never read as that of an invitation" do
      [chose, silent] = for _ <- 1..2, do: SpineAccounts.register!()
      [user] = users_of(chose.credential.id)
      user |> Ash.Changeset.for_update(:update, %{language: "nl"}, authorize?: false) |> Ash.update!(authorize?: false)

      assert MailRecipient.language(:password_reset, chose.credential.id, mods()) == "nl"
      assert MailRecipient.language(:invite, chose.credential.id, Map.delete(mods(), :invitation)) == "en"
      # CONTROL: somebody who chose nothing
      assert MailRecipient.language(:password_reset, silent.credential.id, mods()) == "en"
    end

    test "of an invitation is the default of the organization that invites, not that of another; an unknown one gets the app's" do
      [dutch, silent] = for _ <- 1..2, do: SpineAccounts.register!()

      Identity.Org
      |> Ash.get!(dutch.org.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{language: "nl"}, authorize?: false)
      |> Ash.update!(authorize?: false)

      [from_dutch, from_silent] = for host <- [dutch, silent], do: invite!("guest-#{System.unique_integer([:positive])}@example.test", host)

      assert MailRecipient.language(:invite, from_dutch.id, mods()) == "nl"
      # CONTROL: an organization that chose nothing
      assert MailRecipient.language(:invite, from_silent.id, mods()) == "en"
      refute capture_log(fn -> assert MailRecipient.language(:invite, Ash.UUID.generate(), mods()) == "en" end) =~ "mail_recipient_language"
    end
  end

  describe "through the mailer" do
    defp provider!, do: use_provider!({Recorder, %{notify: self(), from: "noreply@example.test"}})

    test "the provider's resolver yields the registered address for every context, and the host's own resolver for auth mail is not honoured" do
      account = SpineAccounts.register!()
      use_provider!({Recorder, %{notify: self(), resolve_recipient: fn _ -> {:ok, "host@example.test"} end}})

      for {context, opts} <- [
            email_verify: [raw_token: "tok-v", code: "654321"],
            password_reset: [raw_token: "tok-r"],
            account_exists: []
          ] do
        assert {:ok, _} = AuthMailer.dispatch(context, [credential_id: account.credential.id, mods: mods()] ++ opts)
        assert_received {:recorded_delivery, %Message{} = m, config}
        assert m.template_id == to_string(context)
        assert config.resolve_recipient.(m) == {:ok, account.email}
      end
    end

    test "an invite reaches the provider's resolver with the invitation's address" do
      invitation = invite!("invitee-#{System.unique_integer([:positive])}@example.test")
      provider!()

      assert {:ok, _} = AuthMailer.dispatch(:invite, invitation_id: invitation.id, org_id: invitation.org_id, raw_token: "tok-i", mods: mods())
      assert_received {:recorded_delivery, m, config}
      assert {:ok, "invitee-" <> _} = config.resolve_recipient.(m)
    end

    test "an invitation made by Invite.create reaches the provider with a resolver that yields the invitee's address" do
      host = SpineAccounts.register!()
      invitee = "invitee-#{System.unique_integer([:positive])}@example.test"

      scope = %Samen.Scope{
        actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
      }

      provider!()
      invite_mods = %{invitation: Identity.Invitation, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, repo: Samen.WebTest.Repo}

      assert {:ok, _invitation, _raw} = Invite.create(invite_mods, scope, %{email: invitee, role: :member})
      assert_received {:recorded_delivery, %Message{template_id: "invite"} = m, config}
      assert config.resolve_recipient.(m) == {:ok, invitee}
    end

    test "a send with no resolvable address is {:error, :recipient_unresolved} through an adapter that calls the resolver" do
      defmodule CallsResolver do
        use Samen.Delivery.Provider
        @impl true
        def configured?(_), do: true
        @impl true
        def deliver(message, config) do
          with {:ok, _address} <- config.resolve_recipient.(message), do: {:ok, %{provider_message_id: "x"}}
        end
      end

      account = SpineAccounts.register!()
      use_provider!({CallsResolver, %{}})
      [user] = users_of(account.credential.id)
      set_profile_email!(user, "other-#{System.unique_integer([:positive])}@example.test")

      assert {:error, :recipient_unresolved} =
               AuthMailer.dispatch(:email_verify, credential_id: account.credential.id, raw_token: "t", code: "111111", mods: mods())

      # without the modules of the app the answer is the same
      assert {:error, :recipient_unresolved} = AuthMailer.dispatch(:email_verify, credential_id: account.credential.id, raw_token: "t", code: "111111")
    end

    test "a send the provider refuses leaves one warning with the context, the subject id and the reason's tag, never its text" do
      defmodule RefusingProvider do
        use Samen.Delivery.Provider
        @impl true
        def configured?(_), do: true
        @impl true
        def deliver(message, config) do
          {:ok, address} = config.resolve_recipient.(message)
          {:error, {:rejected, 422, "provider says no to #{address} for #{config.text_body}"}}
        end
      end

      account = SpineAccounts.register!()
      use_provider!({RefusingProvider, %{}})
      token = "REFUSEDTOKEN" <> String.duplicate("q", 12)

      log =
        capture_log(fn ->
          assert {:error, {:rejected, 422, _}} =
                   AuthMailer.dispatch(:email_verify, credential_id: account.credential.id, raw_token: token, code: "246810", mods: mods())
        end)

      warnings = log |> String.split("\n") |> Enum.filter(&(&1 =~ "[AuthMailer]" and &1 =~ "FAILED"))
      assert [line] = Enum.uniq(warnings)
      assert line =~ "context=email_verify"
      assert line =~ "subscriber_id=#{account.credential.id}"
      assert line =~ "reason=rejected"
      for secret <- [account.email, token, "246810", "provider says no"], do: refute(log =~ secret)
    end

    test "no outcome logs an address, a token or a code" do
      defmodule MixedOutcomes do
        use Samen.Delivery.Provider
        @impl true
        def configured?(config), do: Map.get(config, :configured, true)
        @impl true
        def deliver(message, config) do
          case config.resolve_recipient.(message) do
            {:ok, _address} -> {:ok, %{provider_message_id: "ok"}}
            {:error, reason} -> {:error, reason}
          end
        end
      end

      account = SpineAccounts.register!()
      token = "SECRETTOKEN" <> String.duplicate("z", 20)
      code = "918273"
      opts = [credential_id: account.credential.id, raw_token: token, code: code, mods: mods()]

      sent =
        capture_log(fn ->
          use_provider!({MixedOutcomes, %{}})
          assert {:ok, _} = AuthMailer.dispatch(:email_verify, opts)
        end)

      blocked =
        capture_log(fn ->
          use_provider!({MixedOutcomes, %{configured: false}})
          assert {:error, :adapter_unconfigured} = AuthMailer.dispatch(:email_verify, opts)
        end)

      unresolved =
        capture_log(fn ->
          use_provider!({MixedOutcomes, %{}})
          assert {:error, :recipient_unresolved} = AuthMailer.dispatch(:email_verify, Keyword.delete(opts, :mods))
        end)

      suppressed =
        capture_log(fn ->
          Application.put_env(:samen_core, Samen.Delivery.Chokepoint, suppression_module: AlwaysSuppressed)
          use_provider!({MixedOutcomes, %{}})
          assert {:error, :suppressed} = AuthMailer.dispatch(:email_verify, opts)
        end)

      for {name, log} <- [sent: sent, blocked: blocked, unresolved: unresolved, suppressed: suppressed] do
        refute log =~ account.email, "#{name}: the address was logged"
        refute log =~ token, "#{name}: the token was logged"
        refute log =~ code, "#{name}: the code was logged"
      end

      assert blocked =~ account.credential.id
      assert unresolved =~ account.credential.id
      assert suppressed =~ account.credential.id
    end
  end
end

defmodule AlwaysSuppressed do
  @moduledoc false
  def suppressed?(_org_id, _subscriber_id), do: true
end
