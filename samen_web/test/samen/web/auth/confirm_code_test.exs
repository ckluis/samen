defmodule Samen.Web.Auth.ConfirmCodeTest do
  @moduledoc """
  The six-digit confirmation code (`Samen.Identity.Confirm`, `Samen.Auth.TokenMint`), against the samen_web test
  host's Identity mount:

    1. the generator: six decimal digits, leading zeros kept, every code equally likely (the rejection limit);
    2. what is stored: a digest that binds the credential, never the code; a 15 minute lifetime;
    3. a right code verifies; the link and the code revoke each other; replay is refused;
    4. at most 5 attempts per code row, durable and atomic (also under parallel attempts);
    5. an expired code is refused; a code for one credential never verifies another;
    6. a resend revokes the older pair; a decoy id never verifies.

  Every refusal sits next to a positive control that proves the same code works when it should.

  The bound on guessing, as arithmetic: one code row takes 5 attempts, and an account takes at most 50 comparisons of a
  guess with a live code per 24-hour window (a fixed window; `:confirm_code_account`, kept under the credential id and
  the password fingerprint the browser's marker names), so a browser that proved the password gets at most 50 wrong
  guesses per window at one account, against 10^6 possible codes. The link in the mail is not counted against this limit.
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Identity.Confirm
  alias Samen.Identity.LoginFailure
  alias Samen.Identity.Register
  alias Samen.WebTest.Operator.AuthToken
  alias Samen.WebTest.Operator.Credential
  alias Samen.WebTest.Operator.LoginFailure, as: LoginFailureResource
  alias Samen.WebTest.Operator.Membership
  alias Samen.WebTest.Operator.Org
  alias Samen.WebTest.Operator.User

  setup do
    prev_env = Application.get_env(:samen_core, :delivery_env)
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    Application.put_env(:samen_core, :delivery_env, :test)
    Application.put_env(:samen_core, EmailWorker, adapter: Samen.Delivery.LocalSink)

    on_exit(fn ->
      restore(:delivery_env, prev_env)
      restore(EmailWorker, prev_worker)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, val), do: Application.put_env(:samen_core, key, val)

  defp register_mods,
    do: %{org: Org, credential: Credential, user: User, membership: Membership, auth_token: AuthToken, repo: Repo}

  defp confirm_mods,
    do: %{
      credential: Credential,
      auth_token: AuthToken,
      login_failure: LoginFailureResource,
      user_identity: Samen.WebTest.Operator.UserIdentity,
      session: Samen.WebTest.Operator.Session,
      repo: Repo
    }

  defp register! do
    attrs = %{
      org_name: "Code Co #{System.unique_integer([:positive])}",
      first_name: "Ada",
      last_name: "Lovelace",
      email: "code-#{System.unique_integer([:positive])}@example.test",
      password: "correct horse battery staple"
    }

    {:ok, result} = Register.register(attrs, register_mods())
    Map.put(result, :email, attrs.email)
  end

  defp verified?(credential_id) do
    [c] =
      Credential
      |> Ash.Query.ensure_selected([:id, :verified_at])
      |> Ash.Query.filter(id == ^credential_id)
      |> Ash.read!(authorize?: false)

    not is_nil(c.verified_at)
  end

  defp code_rows(credential_id) do
    AuthToken
    |> Ash.Query.filter(credential_id == ^credential_id and context == :confirm_code)
    |> Ash.Query.ensure_selected([:id, :token_digest, :context, :expires_at, :consumed_at, :inserted_at])
    |> Ash.read!(authorize?: false)
  end

  # Replace the credential's code row by one holding `code` (its digest is bound to the credential like a minted one).
  defp replace_code_row!(%{credential: %{id: cred}, email: email}, code) do
    {:ok, bidx} = BlindIndex.compute(email)
    for row <- code_rows(cred), do: Ash.destroy!(row, authorize?: false)

    AuthToken
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, cred)
    |> Ash.Changeset.force_change_attribute(:token_digest, TokenMint.code_digest(cred, code))
    |> Ash.Changeset.force_change_attribute(:context, :confirm_code)
    |> Ash.Changeset.force_change_attribute(:sent_to_bidx, bidx)
    |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.add(DateTime.utc_now(), 600, :second))
    |> Ash.create!()
  end

  defp mails_for(credential_id),
    do: for(m <- LocalSink.messages(), m.to_subscriber_id == credential_id, m.template == "email_verify", do: m)

  defp code_of(message) do
    [_, code] = Regex.run(~r/confirmation code is ([0-9]{6})/, message.text_body)
    code
  end

  defp token_of(message) do
    [_, token] = Regex.run(~r|/verify/([A-Za-z0-9_\-]+)|, message.action_link)
    token
  end

  defp wrong_code(right), do: if(right == "000000", do: "000001", else: "000000")

  defp put_row_time(row, attrs) do
    Enum.reduce(attrs, Ash.Changeset.for_update(row, :update, %{}, authorize?: false), fn {k, v}, cs ->
      Ash.Changeset.force_change_attribute(cs, k, v)
    end)
    |> Ash.update!()
  end

  # ===========================================================================
  # 1. The generator
  # ===========================================================================

  describe "the code generator" do
    test "six digits, leading zeros kept, from the low end to the top of the range" do
      assert {:ok, "000000"} = TokenMint.code_from_bytes(<<0::32>>)
      assert {:ok, "000007"} = TokenMint.code_from_bytes(<<7::32>>)
      assert {:ok, "999999"} = TokenMint.code_from_bytes(<<999_999::32>>)
      assert {:ok, "000000"} = TokenMint.code_from_bytes(<<1_000_000::32>>)
    end

    test "the rejection limit is the largest multiple of 10^6 in 32 bits: every code is equally likely" do
      # 4_294_000_000 = 4294 * 10^6; 2^32 - 4_294_000_000 = 967_296 values are the uneven remainder
      assert {:ok, "999999"} = TokenMint.code_from_bytes(<<4_293_999_999::32>>)
      assert :reject = TokenMint.code_from_bytes(<<4_294_000_000::32>>)
      assert :reject = TokenMint.code_from_bytes(<<4_294_967_295::32>>)

      # every residue is hit exactly 4294 times below the limit (checked on the first and last full cycles)
      for residue <- [0, 1, 500_000, 999_998, 999_999] do
        hits = Enum.count(0..4293, &match?({:ok, _}, TokenMint.code_from_bytes(<<(&1 * 1_000_000 + residue)::32>>)))
        assert hits == 4294
      end
    end

    test "a generated code is exactly six decimal digits" do
      for _ <- 1..500 do
        assert TokenMint.generate_code() =~ ~r/\A[0-9]{6}\z/
      end
    end

    test "the stored digest binds the credential id and the code" do
      assert TokenMint.code_digest("cred-a", "123456") == TokenMint.digest("cred-a:123456")
      refute TokenMint.code_digest("cred-a", "123456") == TokenMint.code_digest("cred-b", "123456")
      refute TokenMint.code_digest("cred-a", "123456") == TokenMint.digest("123456")
    end
  end

  # ===========================================================================
  # 2. What sign-up mints and stores
  # ===========================================================================

  describe "what is minted and stored" do
    test "the mint instant has microsecond precision: the attribute and the column" do
      assert Ash.Resource.Info.attribute(AuthToken, :inserted_at).type == Ash.Type.UtcDatetimeUsec

      %{rows: [[precision]]} =
        Ecto.Adapters.SQL.query!(Repo, "SELECT datetime_precision FROM information_schema.columns WHERE table_name = 'wot_auth_token' AND column_name = 'wot_inserted_at'")

      assert precision == 6
    end

    test "sign-up mints the link and a code row together; the row holds the credential-bound digest and no code" do
      result = register!()
      assert result.raw_confirm_code =~ ~r/\A[0-9]{6}\z/

      [row] = code_rows(result.credential.id)
      assert row.token_digest == TokenMint.code_digest(result.credential.id, result.raw_confirm_code)
      refute row.token_digest == TokenMint.digest(result.raw_confirm_code)
      refute inspect(row) =~ result.raw_confirm_code

      # the code lives 15 minutes, measured from the row's own mint time
      assert Confirm.code_ttl_seconds() == 15 * 60
      assert DateTime.diff(row.expires_at, row.inserted_at, :second) in (15 * 60 - 1)..(15 * 60 + 1)
    end
  end

  # ===========================================================================
  # 3. One consume path
  # ===========================================================================

  describe "the rule for needing confirmation" do
    test "required?/1 and required_expr/0 are one rule: a password and an address not confirmed" do
      sso = fn verified_at ->
        Credential
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:email_bidx, elem(BlindIndex.compute("sso-#{System.unique_integer([:positive])}@example.test"), 1))
        |> Ash.Changeset.force_change_attribute(:password_hash, nil)
        |> Ash.Changeset.force_change_attribute(:verified_at, verified_at)
        |> Ash.create!()
      end

      confirmed = register!()
      {:ok, _} = Confirm.consume(confirmed.raw_verify_token, confirm_mods())

      cases = [
        {register!().credential.id, true},
        {confirmed.credential.id, false},
        {sso.(nil).id, false},
        {sso.(DateTime.utc_now() |> DateTime.truncate(:second)).id, false}
      ]

      for {id, expected} <- cases do
        credential =
          Credential
          |> Ash.Query.filter(id == ^id)
          |> Ash.Query.ensure_selected([:id, :password_hash, :verified_at])
          |> Ash.read_one!(authorize?: false)

        assert Confirm.required?(credential) == expected

        in_query? =
          Credential |> Ash.Query.filter(id == ^id) |> Ash.Query.filter(^Confirm.required_expr()) |> Ash.read!(authorize?: false) != []

        assert in_query? == expected
      end
    end
  end

  describe "a right code" do
    test "verifies the credential once; replaying it is refused" do
      result = register!()
      refute verified?(result.credential.id)

      assert {:ok, updated} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
      assert updated.id == result.credential.id
      assert verified?(result.credential.id)

      assert {:error, :locked} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
    end

    test "digits typed with spaces around them count; anything but six digits does not" do
      result = register!()

      assert {:error, :invalid_code} =
               Confirm.consume_code(result.credential.id, result.raw_confirm_code <> "7", confirm_mods())

      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, "", confirm_mods())
      refute verified?(result.credential.id)

      spaced = " " <> String.slice(result.raw_confirm_code, 0, 3) <> " " <> String.slice(result.raw_confirm_code, 3, 3) <> " "
      assert {:ok, _} = Confirm.consume_code(result.credential.id, spaced, confirm_mods())
    end

    test "a credential id or a code that is not text is refused at the door, not compared" do
      result = register!()
      not_text = List.first([nil])

      # refused by consume_code/3's own clause, not by a function it would have reached with the bad value
      assert_raise FunctionClauseError, ~r/Confirm\.consume_code\/4/, fn ->
        Confirm.consume_code(result.credential.id, not_text, confirm_mods())
      end

      assert_raise FunctionClauseError, ~r/Confirm\.consume_code\/4/, fn ->
        Confirm.consume_code(not_text, result.raw_confirm_code, confirm_mods())
      end

      refute verified?(result.credential.id)
    end

    test "using the code revokes the link; the link then verifies nothing" do
      result = register!()
      assert {:ok, _} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
      assert {:error, :invalid_token} = Confirm.consume(result.raw_verify_token, confirm_mods())
    end

    test "using the link revokes the code; the code then verifies nothing" do
      result = register!()
      assert {:ok, _} = Confirm.consume(result.raw_verify_token, confirm_mods())
      assert verified?(result.credential.id)
      assert {:error, :locked} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
      assert Enum.all?(code_rows(result.credential.id), &(not is_nil(&1.consumed_at)))
    end
  end

  # ===========================================================================
  # 4. Attempts
  # ===========================================================================

  describe "attempts" do
    test "four wrong codes leave the right one working (positive control for the cap)" do
      result = register!()
      wrong = wrong_code(result.raw_confirm_code)

      for _ <- 1..4,
          do: assert({:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods()))

      assert {:ok, _} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
    end

    test "the 5th wrong code revokes the row; the right code is refused after that" do
      result = register!()
      wrong = wrong_code(result.raw_confirm_code)

      for _ <- 1..5,
          do: assert({:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods()))

      assert [%{consumed_at: %DateTime{}}] = code_rows(result.credential.id)
      assert {:error, :locked} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
      refute verified?(result.credential.id)
    end

    test "the attempt count is kept in the durable counter, keyed by the credential id and the code row's id" do
      result = register!()
      [row] = code_rows(result.credential.id)
      wrong = wrong_code(result.raw_confirm_code)
      key = "#{result.credential.id}:#{row.id}"

      assert LoginFailure.count(LoginFailureResource, :confirm_code, key) == 0
      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods())
      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods())
      assert LoginFailure.count(LoginFailureResource, :confirm_code, key) == 2
    end

    test "a new code starts its own count; the old row's attempts do not carry over" do
      result = register!()
      wrong = wrong_code(result.raw_confirm_code)
      for _ <- 1..5, do: Confirm.consume_code(result.credential.id, wrong, confirm_mods())
      assert {:error, :locked} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())

      {:ok, bidx} = BlindIndex.compute(result.email)
      {:ok, minted} = Confirm.mint(confirm_mods(), result.credential.id, bidx)
      assert {:ok, _} = Confirm.consume_code(result.credential.id, minted.code, confirm_mods())
    end
  end

  describe "the account's 50 compares per 24 hours" do
    # one fresh code row per 5 wrong compares, so the row's own limit never ends it first
    defp spend_wrong_compares!(result, n) do
      for _round <- 1..div(n, 5) do
        assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())
        [newest | _] = mails_for(result.credential.id)
        wrong = wrong_code(code_of(newest))

        for _ <- 1..5 do
          assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods())
        end
      end
    end

    test "after 50 wrong compares the 51st attempt, with the RIGHT code, is refused and the account stays unconfirmed; the link still confirms" do
      result = register!()
      spend_wrong_compares!(result, 50)

      assert LoginFailure.count(LoginFailureResource, :confirm_code_account, "#{result.credential.id}:") == 50

      # a fresh row with its right code, a 51st compare
      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())
      [newest | _] = mails_for(result.credential.id)
      assert {:error, :account_locked} = Confirm.consume_code(result.credential.id, code_of(newest), confirm_mods())
      refute verified?(result.credential.id)

      # the link in the same mail is not affected by the counter
      assert {:ok, _} = Confirm.consume(token_of(newest), confirm_mods())
      assert verified?(result.credential.id)
    end

    test "49 wrong compares leave the right code working (positive control for the cap)" do
      result = register!()
      # 45 over 9 fresh rows, then 4 on a tenth
      spend_wrong_compares!(result, 45)
      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())
      [newest | _] = mails_for(result.credential.id)

      for _ <- 1..4,
          do: assert({:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong_code(code_of(newest)), confirm_mods()))

      assert {:ok, _} = Confirm.consume_code(result.credential.id, code_of(newest), confirm_mods())
    end
  end

  describe "the account counter" do
    test "moves once per live row a submission is compared against: two live rows, one submission, two comparisons" do
      result = register!()
      {:ok, bidx} = BlindIndex.compute(result.email)
      {:ok, _row, _code} = TokenMint.mint_code(AuthToken, result.credential.id, bidx, Confirm.code_ttl_seconds())
      assert length(code_rows(result.credential.id)) == 2

      key = "#{result.credential.id}:fp-a"
      assert LoginFailure.count(LoginFailureResource, :confirm_code_account, key) == 0
      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong_code(result.raw_confirm_code), confirm_mods(), fingerprint: "fp-a")
      assert LoginFailure.count(LoginFailureResource, :confirm_code_account, key) == 2
    end

    test "a call with no live row counts once" do
      decoy = Ecto.UUID.generate()
      assert {:error, :locked} = Confirm.consume_code(decoy, "123456", confirm_mods(), fingerprint: "fp-d")
      assert LoginFailure.count(LoginFailureResource, :confirm_code_account, "#{decoy}:fp-d") == 1
    end

    test "is kept per password fingerprint: 50 comparisons under one password leave the next password a fresh budget" do
      result = register!()

      for _ <- 1..10 do
        assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())
        [newest | _] = mails_for(result.credential.id)

        for _ <- 1..5 do
          assert {:error, :invalid_code} =
                   Confirm.consume_code(result.credential.id, wrong_code(code_of(newest)), confirm_mods(), fingerprint: "old")
        end
      end

      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())
      [newest | _] = mails_for(result.credential.id)
      code = code_of(newest)
      assert {:error, :account_locked} = Confirm.consume_code(result.credential.id, code, confirm_mods(), fingerprint: "old")
      assert {:ok, _} = Confirm.consume_code(result.credential.id, code, confirm_mods(), fingerprint: "new")
    end
  end

  describe "a mint ends the pairs minted before it" do
    defp committed_credential! do
      email = "order-#{System.unique_integer([:positive])}@example.test"
      {:ok, bidx} = BlindIndex.compute(email)

      credential =
        Credential
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:password_hash, "x")
        |> Ash.Changeset.force_change_attribute(:hash_scheme, "pbkdf2")
        |> Ash.Changeset.force_change_attribute(:verified_at, nil)
        |> Ash.create!()

      on_exit(fn ->
        Repo.delete_all(from(f in "wol_login_failure", where: like(f.wol_key_value, ^"#{credential.id}%")))
        Repo.delete_all(from(t in "wot_auth_token", where: t.wot_credential_id == type(^credential.id, Ecto.UUID)))
        Repo.delete_all(from(c in "woc_credential", where: c.woc_id == type(^credential.id, Ecto.UUID)))
      end)

      {credential, email}
    end

    defp live(rows), do: Enum.filter(rows, &is_nil(&1.consumed_at))

    defp link_rows_of(credential_id) do
      AuthToken
      |> Ash.Query.filter(credential_id == ^credential_id and context == :email_verify)
      |> Ash.Query.ensure_selected([:id, :token_digest, :consumed_at, :inserted_at])
      |> Ash.read!(authorize?: false)
    end

    # Two requests that BOTH minted before either revoked: the two steps driven in either order.
    for order <- [:earlier_revokes_first, :later_revokes_first] do
      test "two requests that both mint before either revokes leave exactly one pair working (#{order})" do
        result = register!()
        cid = result.credential.id
        {:ok, bidx} = BlindIndex.compute(result.email)
        {:ok, earlier} = Confirm.mint(confirm_mods(), cid, bidx)
        {:ok, later} = Confirm.mint(confirm_mods(), cid, bidx)

        revoke = fn pair ->
          for {context, row} <- [email_verify: pair.link_row, confirm_code: pair.code_row],
              do: Samen.Auth.TokenConsume.revoke_unused(AuthToken, cid, context, row)
        end

        if unquote(order) == :earlier_revokes_first do
          revoke.(earlier)
          revoke.(later)
        else
          revoke.(later)
          revoke.(earlier)
        end

        # the sign-up's pair and the earlier pair are ended; the pair minted last is the one that works
        assert [%{id: live_code}] = live(code_rows(cid))
        assert [%{id: live_link}] = live(link_rows_of(cid))
        assert live_code == later.code_row.id
        assert live_link == later.link_row.id

        assert {:error, :invalid_code} = Confirm.consume_code(cid, earlier.code, confirm_mods())
        assert {:error, :invalid_token} = Confirm.consume(earlier.raw_token, confirm_mods())
        assert {:ok, _} = Confirm.consume_code(cid, later.code, confirm_mods())
      end
    end

    # Two code rows of one credential with the SAME mint instant (set in SQL, whatever the clock did): the one lower in
    # (instant, id) is ended by the other's mint; the higher one is not ended by the lower one's.
    defp same_instant_pair! do
      result = register!()
      {:ok, bidx} = BlindIndex.compute(result.email)
      {:ok, _row, _code} = TokenMint.mint_code(AuthToken, result.credential.id, bidx, Confirm.code_ttl_seconds())
      [a, b] = code_rows(result.credential.id)
      {lower, higher} = if a.id < b.id, do: {a, b}, else: {b, a}

      instant = DateTime.utc_now() |> DateTime.add(-30, :second)

      Ecto.Adapters.SQL.query!(Repo, "UPDATE wot_auth_token SET wot_inserted_at = $1 WHERE wot_id = ANY($2)", [
        instant,
        [Ecto.UUID.dump!(lower.id), Ecto.UUID.dump!(higher.id)]
      ])

      {result, lower, higher}
    end

    test "rows with the same mint instant: the one lower in the order is ended by the higher one's mint" do
      {result, lower, higher} = same_instant_pair!()
      assert {:ok, 1} = Samen.Auth.TokenConsume.revoke_unused(AuthToken, result.credential.id, :confirm_code, higher)
      assert [%{id: id}] = live(code_rows(result.credential.id))
      assert id == higher.id
      assert lower.id != higher.id
    end

    test "rows with the same mint instant: the lower one's mint does not end the higher one" do
      {result, lower, higher} = same_instant_pair!()
      assert {:ok, 0} = Samen.Auth.TokenConsume.revoke_unused(AuthToken, result.credential.id, :confirm_code, lower)
      assert [_, _] = live(code_rows(result.credential.id))
      assert higher.id > lower.id
    end
  end

  describe "a mint ends the pairs minted before it (parallel requests, committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      :ok
    end

    test "three parallel requests leave exactly one code and one link working" do
      {credential, email} = committed_credential!()

      results =
        1..3
        |> Task.async_stream(fn _ -> Confirm.resend(email, confirm_mods()) end, max_concurrency: 3, ordered: false, timeout: 30_000)
        |> Enum.map(fn {:ok, r} -> r end)

      assert results == [{:ok, :sent}, {:ok, :sent}, {:ok, :sent}]
      assert [%{token_digest: live_digest}] = live(code_rows(credential.id))
      assert [_one] = live(link_rows_of(credential.id))

      messages = mails_for(credential.id)
      assert length(messages) == 3
      works = Enum.filter(messages, &(TokenMint.code_digest(credential.id, code_of(&1)) == live_digest))
      assert [survivor] = works
      for m <- messages -- [survivor], do: assert({:error, :invalid_code} = Confirm.consume_code(credential.id, code_of(m), confirm_mods()))
      assert {:ok, _} = Confirm.consume_code(credential.id, code_of(survivor), confirm_mods())
    end
  end

  describe "attempts under parallel requests (committed rows, separate connections)" do
    setup do
      Samen.TestSandbox.auto!(Repo)

      email = "parallel-#{System.unique_integer([:positive])}@example.test"
      {:ok, bidx} = BlindIndex.compute(email)

      credential =
        Credential
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:password_hash, "x")
        |> Ash.Changeset.force_change_attribute(:hash_scheme, "pbkdf2")
        |> Ash.Changeset.force_change_attribute(:verified_at, nil)
        |> Ash.create!()

      on_exit(fn ->
        Repo.delete_all(from(f in "wol_login_failure", where: like(f.wol_key_value, ^"#{credential.id}%")))
        Repo.delete_all(from(t in "wot_auth_token", where: t.wot_credential_id == type(^credential.id, Ecto.UUID)))
        Repo.delete_all(from(c in "woc_credential", where: c.woc_id == type(^credential.id, Ecto.UUID)))
      end)

      {:ok, credential: credential, bidx: bidx, email: email}
    end

    test "N parallel wrong attempts are compared at most 5 times; the right code is then refused", %{
      credential: credential,
      bidx: bidx
    } do
      {:ok, _row, code} = TokenMint.mint_code(AuthToken, credential.id, bidx, Confirm.code_ttl_seconds())
      wrong = wrong_code(code)

      results =
        1..30
        |> Task.async_stream(fn _ -> Confirm.consume_code(credential.id, wrong, confirm_mods()) end,
          max_concurrency: 30,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, &(&1 == {:error, :invalid_code})) == 5
      assert Enum.count(results, &(&1 == {:error, :locked})) == 25

      assert {:error, :locked} = Confirm.consume_code(credential.id, code, confirm_mods())
    end

    test "parallel wrong compares never exceed the account's 50: with 47 spent, exactly 3 more are compared", %{
      credential: credential,
      bidx: bidx
    } do
      {:ok, _row, code} = TokenMint.mint_code(AuthToken, credential.id, bidx, Confirm.code_ttl_seconds())
      for _ <- 1..47, do: LoginFailure.bump!(LoginFailureResource, :confirm_code_account, "#{credential.id}:", 86_400)
      wrong = wrong_code(code)

      results =
        1..10
        |> Task.async_stream(fn _ -> Confirm.consume_code(credential.id, wrong, confirm_mods()) end,
          max_concurrency: 10,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      # the row alone would allow 5; the account's counter allows 3
      assert Enum.count(results, &(&1 == {:error, :invalid_code})) == 3
      assert Enum.count(results, &(&1 == {:error, :account_locked})) == 7
    end

    test "positive control: parallel RIGHT attempts verify exactly once", %{credential: credential, bidx: bidx} do
      {:ok, _row, code} = TokenMint.mint_code(AuthToken, credential.id, bidx, Confirm.code_ttl_seconds())

      results =
        1..4
        |> Task.async_stream(fn _ -> Confirm.consume_code(credential.id, code, confirm_mods()) end,
          max_concurrency: 4,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    end
  end

  describe "two sign-ups for one new address at once (committed rows, two processes)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      :ok
    end

    test "the loser's unique violation on the address is answered as the duplicate case" do
      email = "race-#{System.unique_integer([:positive])}@example.test"

      attrs = fn ->
        %{org_name: "Race Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: "correct horse battery staple"}
      end

      parent = self()

      # both pass the "does the address exist" check before either has written
      hook = fn ->
        send(parent, {:checked, self()})

        receive do
          :go -> :ok
        after
          10_000 -> :timed_out
        end
      end

      winner_task = Task.async(fn -> Register.register(attrs.(), register_mods(), after_precheck: hook) end)
      assert_receive {:checked, winner}, 10_000
      loser_task = Task.async(fn -> Register.register(attrs.(), register_mods(), after_precheck: hook) end)
      assert_receive {:checked, loser}, 10_000

      send(winner, :go)
      assert {:ok, %{status: :registered} = registered} = Task.await(winner_task, 30_000)
      send(loser, :go)
      assert {:ok, %{status: :duplicate, credential_id: credential_id}} = Task.await(loser_task, 30_000)
      assert credential_id == registered.credential.id

      purge_account!(registered)
    end
  end

  # Remove what a committed sign-up left (the audit row is append-only and stays).
  defp purge_account!(%{credential: credential, user: user, membership: membership, org: org}) do
    delete = fn resource, id ->
      table = AshPostgres.DataLayer.Info.table(resource)
      column = Ash.Resource.Info.attribute(resource, :id).source |> to_string()
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table} WHERE #{column} = $1", [Ecto.UUID.dump!(id)])
    end

    Repo.delete_all(from(t in "wot_auth_token", where: t.wot_credential_id == type(^credential.id, Ecto.UUID)))
    delete.(Membership, membership.id)
    delete.(User, user.id)
    delete.(Credential, credential.id)
    delete.(Org, org.id)
  end

  # ===========================================================================
  # 5. Expiry and the credential binding
  # ===========================================================================

  describe "expiry and binding" do
    test "an expired code is never accepted and the credential stays unconfirmed; a fresh account's code is accepted (positive control)" do
      fresh = register!()
      expired = register!()
      [row] = code_rows(expired.credential.id)
      put_row_time(row, expires_at: DateTime.add(row.inserted_at, -5, :second))

      refute match?({:ok, _}, Confirm.consume_code(expired.credential.id, expired.raw_confirm_code, confirm_mods()))
      refute verified?(expired.credential.id)
      assert {:ok, _} = Confirm.consume_code(fresh.credential.id, fresh.raw_confirm_code, confirm_mods())
    end

    test "an expired code is answered as locked; a fresh account's code, checked the same way, is accepted (positive control)" do
      fresh = register!()
      expired = register!()

      [row] = code_rows(expired.credential.id)
      put_row_time(row, expires_at: DateTime.add(row.inserted_at, -5, :second))

      assert {:error, :locked} = Confirm.consume_code(expired.credential.id, expired.raw_confirm_code, confirm_mods())
      refute verified?(expired.credential.id)

      assert {:ok, _} = Confirm.consume_code(fresh.credential.id, fresh.raw_confirm_code, confirm_mods())
    end

    test "A's code never verifies B: B's marker with A's code is refused, B's own code is accepted" do
      a = register!()
      b = register!()
      # the digits differ (the rows are minted for both, then B's is replaced if the two happen to be equal)
      b_code = if b.raw_confirm_code == a.raw_confirm_code, do: wrong_code(a.raw_confirm_code), else: b.raw_confirm_code
      if b_code != b.raw_confirm_code, do: replace_code_row!(b, b_code)

      assert {:error, :invalid_code} = Confirm.consume_code(b.credential.id, a.raw_confirm_code, confirm_mods())
      refute verified?(b.credential.id)
      assert {:ok, _} = Confirm.consume_code(b.credential.id, b_code, confirm_mods())
      refute verified?(a.credential.id)
    end

    test "the same digits minted for A and B are stored as different digests, and each verifies only its own credential" do
      a = register!()
      b = register!()
      replace_code_row!(a, "123456")
      replace_code_row!(b, "123456")

      [row_a] = code_rows(a.credential.id)
      [row_b] = code_rows(b.credential.id)
      refute row_a.token_digest == row_b.token_digest

      assert {:ok, _} = Confirm.consume_code(a.credential.id, "123456", confirm_mods())
      assert verified?(a.credential.id)
      refute verified?(b.credential.id)
      assert [%{consumed_at: nil}] = code_rows(b.credential.id)
      assert {:ok, _} = Confirm.consume_code(b.credential.id, "123456", confirm_mods())
    end

    test "a credential with no code row of its own gets no verification from another's" do
      a = register!()
      b = register!()
      for row <- code_rows(b.credential.id), do: Ash.destroy!(row, authorize?: false)

      assert {:error, :locked} = Confirm.consume_code(b.credential.id, a.raw_confirm_code, confirm_mods())
      refute verified?(b.credential.id)
    end

    test "an id that names no credential never verifies, whatever is typed, and is counted like a real one" do
      decoy = Ecto.UUID.generate()
      assert {:error, :locked} = Confirm.consume_code(decoy, "123456", confirm_mods())
      assert LoginFailure.count(LoginFailureResource, :confirm_code, decoy) == 1
    end
  end

  # ===========================================================================
  # 6. Resend
  # ===========================================================================

  describe "resend" do
    test "a resend revokes the older pair and the newest pair works" do
      result = register!()

      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())

      # the older code is compared against the newer row and fails; the older link is gone
      assert {:error, :invalid_code} =
               Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())

      assert {:error, :invalid_token} = Confirm.consume(result.raw_verify_token, confirm_mods())
      refute verified?(result.credential.id)

      assert [live] = Enum.filter(code_rows(result.credential.id), &is_nil(&1.consumed_at))
      assert [older] = Enum.filter(code_rows(result.credential.id), &(not is_nil(&1.consumed_at)))
      assert older.token_digest == TokenMint.code_digest(result.credential.id, result.raw_confirm_code)
      assert live.token_digest == TokenMint.code_digest(result.credential.id, code_of(hd(mails_for(result.credential.id))))
    end

    test "mints in the same second: only the newest code and the newest link work" do
      result = register!()
      for _ <- 1..4, do: assert({:ok, :sent} = Confirm.resend(result.email, confirm_mods()))

      [newest | older] = mails_for(result.credential.id)
      assert length(older) == 3

      for m <- older do
        assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, code_of(m), confirm_mods())
        assert {:error, :invalid_token} = Confirm.consume(token_of(m), confirm_mods())
      end

      assert {:error, :invalid_token} = Confirm.consume(result.raw_verify_token, confirm_mods())
      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())
      refute verified?(result.credential.id)

      assert {:ok, _} = Confirm.consume_code(result.credential.id, code_of(newest), confirm_mods())
    end

    test "the newest link works when it is used instead of the code" do
      result = register!()
      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())
      [newest | _] = mails_for(result.credential.id)
      assert {:ok, _} = Confirm.consume(token_of(newest), confirm_mods())
    end

    test "the resend mail carries the code and the link, and the subject has no code" do
      result = register!()
      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())

      [message | _] =
        for m <- Samen.Delivery.LocalSink.messages(),
            m.to_subscriber_id == result.credential.id,
            m.template == "email_verify",
            do: m

      assert [_, code] = Regex.run(~r/confirmation code is ([0-9]{6})/, message.text_body)
      refute message.subject =~ code
      assert message.text_body =~ "valid for 15 minutes"
      assert message.action_link =~ ~r|^/verify/|
      # the code leads, the link follows
      {code_at, _} = :binary.match(message.text_body, code)
      {link_at, _} = :binary.match(message.text_body, "/verify/")
      assert code_at < link_at

      assert {:ok, _} = Confirm.consume_code(result.credential.id, code, confirm_mods())
    end
  end

end
