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
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.Lifecycle.EmailWorker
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

  defp confirm_mods, do: %{credential: Credential, auth_token: AuthToken, login_failure: LoginFailureResource, repo: Repo}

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
    test "sign-up mints the link and a code row together; the row holds the credential-bound digest and no code" do
      result = register!()
      assert result.raw_confirm_code =~ ~r/\A[0-9]{6}\z/

      [row] = code_rows(result.credential.id)
      assert row.token_digest == TokenMint.code_digest(result.credential.id, result.raw_confirm_code)
      refute row.token_digest == TokenMint.digest(result.raw_confirm_code)
      refute inspect(row) =~ result.raw_confirm_code

      # the code lives 15 minutes
      seconds = DateTime.diff(row.expires_at, DateTime.utc_now(), :second)
      assert seconds in (14 * 60 + 50)..(15 * 60)
      assert Confirm.code_ttl_seconds() == 15 * 60
    end
  end

  # ===========================================================================
  # 3. One consume path
  # ===========================================================================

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
      assert_raise FunctionClauseError, ~r/Confirm\.consume_code\/3/, fn ->
        Confirm.consume_code(result.credential.id, not_text, confirm_mods())
      end

      assert_raise FunctionClauseError, ~r/Confirm\.consume_code\/3/, fn ->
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

    test "the attempt count is kept in the durable counter, keyed by the code row's id" do
      result = register!()
      [row] = code_rows(result.credential.id)
      wrong = wrong_code(result.raw_confirm_code)

      assert LoginFailure.count(LoginFailureResource, :confirm_code, row.id) == 0
      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods())
      assert {:error, :invalid_code} = Confirm.consume_code(result.credential.id, wrong, confirm_mods())
      assert LoginFailure.count(LoginFailureResource, :confirm_code, row.id) == 2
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

  describe "attempts under parallel requests (committed rows, separate connections)" do
    setup do
      Samen.TestSandbox.auto!(Repo)

      {:ok, bidx} = BlindIndex.compute("parallel-#{System.unique_integer([:positive])}@example.test")

      credential =
        Credential
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:password_hash, "x")
        |> Ash.Changeset.force_change_attribute(:hash_scheme, "pbkdf2")
        |> Ash.Changeset.force_change_attribute(:verified_at, nil)
        |> Ash.create!()

      on_exit(fn ->
        row_ids = for r <- code_rows(credential.id), do: r.id
        Repo.delete_all(from(f in "wol_login_failure", where: f.wol_key_value in ^Enum.map(row_ids, &to_string/1)))
        Repo.delete_all(from(t in "wot_auth_token", where: t.wot_credential_id == type(^credential.id, Ecto.UUID)))
        Repo.delete_all(from(c in "woc_credential", where: c.woc_id == type(^credential.id, Ecto.UUID)))
      end)

      {:ok, credential: credential, bidx: bidx}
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

  # ===========================================================================
  # 5. Expiry and the credential binding
  # ===========================================================================

  describe "expiry and binding" do
    test "an expired code is refused; the same code before its time was accepted (positive control)" do
      fresh = register!()
      expired = register!()

      [row] = code_rows(expired.credential.id)
      put_row_time(row, expires_at: DateTime.add(DateTime.utc_now(), -5, :second))

      assert {:error, :locked} = Confirm.consume_code(expired.credential.id, expired.raw_confirm_code, confirm_mods())
      refute verified?(expired.credential.id)

      assert {:ok, _} = Confirm.consume_code(fresh.credential.id, fresh.raw_confirm_code, confirm_mods())
    end

    test "a code minted for credential A never verifies credential B, even with the same digits" do
      a = register!()
      b = register!()
      {:ok, bidx_a} = BlindIndex.compute(a.email)
      {:ok, bidx_b} = BlindIndex.compute(b.email)

      # the same digits for both: replace both rows with rows that hold "123456" under their own credential
      for {cred, bidx} <- [{a.credential.id, bidx_a}, {b.credential.id, bidx_b}] do
        for row <- code_rows(cred), do: Ash.destroy!(row, authorize?: false)

        AuthToken
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:credential_id, cred)
        |> Ash.Changeset.force_change_attribute(:token_digest, TokenMint.code_digest(cred, "123456"))
        |> Ash.Changeset.force_change_attribute(:context, :confirm_code)
        |> Ash.Changeset.force_change_attribute(:sent_to_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.add(DateTime.utc_now(), 600, :second))
        |> Ash.create!()
      end

      refute hd(code_rows(a.credential.id)).token_digest == hd(code_rows(b.credential.id)).token_digest

      # positive control: A's code verifies A, and only A
      assert {:ok, _} = Confirm.consume_code(a.credential.id, "123456", confirm_mods())
      assert verified?(a.credential.id)
      refute verified?(b.credential.id)

      # B's own row is untouched by A's use; a digest minted for A is not a code of B
      [b_row] = code_rows(b.credential.id)
      assert is_nil(b_row.consumed_at)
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
    test "a resend revokes the older pair (aged rows) and the newest pair works" do
      result = register!()

      # age the sign-up pair so the new pair is strictly newer
      hour_ago = DateTime.add(DateTime.utc_now(), -3600, :second)

      for row <- code_rows(result.credential.id) ++ link_rows(result.credential.id),
          do: put_row_time(row, inserted_at: hour_ago)

      assert {:ok, :sent} = Confirm.resend(result.email, confirm_mods())

      # the older code is compared against the newer row and fails; the older link is gone
      assert {:error, :invalid_code} =
               Confirm.consume_code(result.credential.id, result.raw_confirm_code, confirm_mods())

      assert {:error, :invalid_token} = Confirm.consume(result.raw_verify_token, confirm_mods())
      refute verified?(result.credential.id)

      live = Enum.filter(code_rows(result.credential.id), &is_nil(&1.consumed_at))
      assert length(live) == 1
      assert [older] = Enum.filter(code_rows(result.credential.id), &(not is_nil(&1.consumed_at)))
      assert older.token_digest == TokenMint.code_digest(result.credential.id, result.raw_confirm_code)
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

  defp link_rows(credential_id) do
    AuthToken
    |> Ash.Query.filter(credential_id == ^credential_id and context == :email_verify)
    |> Ash.Query.ensure_selected([:id, :inserted_at, :consumed_at])
    |> Ash.read!(authorize?: false)
  end
end
