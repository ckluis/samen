defmodule Samen.Web.Auth.BlindIndexKeyMissingTest do
  @moduledoc """
  A blind-index key that is missing from the key store is never replaced while the host holds blind-index values.
  Under a new key the same email would compute a different index: sign-in would fail for everyone and a registration
  of an existing email would pass the unique index.

  Against the samen_web test host's operator Identity mount (the real `Credential` / `AuthToken` tables):

    * credential exists, key deleted: `BlindIndex.compute/1` is `{:error, :key_missing}`, no key is created, a
      registration with the same email fails and creates nothing, sign-in keeps its generic answer, and every
      refusal is reported without the email and without the key's name
    * controls: with no credential at all the key is created; with the key present everything works
  """
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog

  alias Samen.Auth.BlindIndex
  alias Samen.Identity.Register
  alias Samen.Identity.SignIn
  alias Samen.Kms.FileBacked
  alias Samen.WebTest.Operator.AuthToken
  alias Samen.WebTest.Operator.Credential
  alias Samen.WebTest.Operator.Membership
  alias Samen.WebTest.Operator.Org
  alias Samen.WebTest.Operator.User

  @base Path.join(Mix.Project.build_path(), "blind_index_key_missing_test")
  @password "correct horse battery staple"

  setup do
    dir = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    saved_dir = Application.get_env(:samen_core, :kms_key_dir)
    saved_adapter = Application.get_env(:samen_core, :kms_adapter)
    Application.put_env(:samen_core, :kms_key_dir, dir)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    FileBacked.simulate_outage(false)
    :ok = FileBacked.init!()

    on_exit(fn ->
      if saved_dir,
        do: Application.put_env(:samen_core, :kms_key_dir, saved_dir),
        else: Application.delete_env(:samen_core, :kms_key_dir)

      if saved_adapter,
        do: Application.put_env(:samen_core, :kms_adapter, saved_adapter),
        else: Application.delete_env(:samen_core, :kms_adapter)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp mods do
    %{org: Org, credential: Credential, user: User, membership: Membership, auth_token: AuthToken, repo: Repo}
  end

  defp attrs(email) do
    %{
      org_name: "Key Co #{System.unique_integer([:positive])}",
      first_name: "Ada",
      last_name: "Lovelace",
      email: email,
      password: @password
    }
  end

  defp unique_email, do: "kmiss-#{System.unique_integer([:positive])}@example.test"
  defp bidx_dek(dir), do: Path.join([dir, "subjects", "sys:bidx.dek"])

  defp counts do
    for r <- [Org, Credential, User, Membership, AuthToken], into: %{}, do: {r, Ash.count!(r, authorize?: false)}
  end

  defp key_files(dir), do: dir |> Path.join("subjects") |> File.ls!() |> Enum.sort()

  describe "credential exists, key deleted" do
    setup %{dir: dir} do
      email = unique_email()
      {:ok, %{status: :registered}} = Register.register(attrs(email), mods())
      assert File.exists?(bidx_dek(dir))
      File.rm!(bidx_dek(dir))
      %{email: email, files: key_files(dir)}
    end

    test "compute is refused and no key is created", %{dir: dir, email: email, files: files} do
      log = capture_log(fn -> assert {:error, :key_missing} = BlindIndex.compute(email) end)

      refute File.exists?(bidx_dek(dir))
      assert key_files(dir) == files
      assert log =~ "write=blind_index_key"
      assert log =~ "cause=key_missing"
      refute log =~ email
      refute log =~ "sys:bidx"
    end

    test "registering the same email fails and creates nothing", %{dir: dir, email: email, files: files} do
      before = counts()

      log =
        capture_log(fn ->
          assert {:error, :key_missing} = Register.register(attrs(email), mods())
        end)

      assert counts() == before
      refute File.exists?(bidx_dek(dir))
      assert key_files(dir) == files
      assert log =~ "write=blind_index_key"
      refute log =~ email
      refute log =~ "sys:bidx"
    end

    test "sign-in keeps its generic answer and the failure is reported", %{dir: dir, email: email} do
      log =
        capture_log(fn ->
          assert {:error, :invalid_credentials} = SignIn.authenticate(email, @password, %{credential: Credential})
        end)

      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      refute log =~ email
    end

    test "with the credential's token rows gone the credential's own index still refuses", %{dir: dir, email: email} do
      table = AshPostgres.DataLayer.Info.table(AuthToken)
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
      assert Ash.count!(AuthToken, authorize?: false) == 0

      capture_log(fn -> assert {:error, :key_missing} = BlindIndex.compute(email) end)
      refute File.exists?(bidx_dek(dir))
    end
  end

  describe "no repo configured" do
    setup do
      saved = Application.get_env(:samen_core, :vault_repo)
      Application.delete_env(:samen_core, :vault_repo)
      on_exit(fn -> Application.put_env(:samen_core, :vault_repo, saved) end)
    end

    test "a production build refuses and creates nothing", %{dir: dir} do
      log = capture_log(fn -> assert {:error, :key_missing} = BlindIndex.ensure_bidx_key(fn -> :prod end) end)

      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      assert log =~ "cause=key_missing"
      refute log =~ "sys:bidx"
    end

    test "development and test create the key", %{dir: dir} do
      assert :ok = BlindIndex.ensure_bidx_key(fn -> :dev end)
      assert File.exists?(bidx_dek(dir))
    end

    test "with the key present no repo is needed, in production too", %{dir: dir} do
      assert :ok = BlindIndex.ensure_bidx_key(fn -> :dev end)
      assert :ok = BlindIndex.ensure_bidx_key(fn -> :prod end)
      assert File.exists?(bidx_dek(dir))
    end
  end

  describe "a store that cannot answer" do
    defmodule Down do
      @moduledoc false
      def attest(_), do: {:error, :unavailable}
    end

    test "the error is handed through and no key is created", %{dir: dir} do
      Application.put_env(:samen_core, :kms_adapter, Down)

      assert {:error, :unavailable} = BlindIndex.ensure_bidx_key()
      refute File.exists?(bidx_dek(dir))
    end
  end

  describe "controls" do
    test "with no blind-index value in the database the key is created", %{dir: dir} do
      assert counts() == %{Org => 0, Credential => 0, User => 0, Membership => 0, AuthToken => 0}
      refute File.exists?(bidx_dek(dir))

      assert {:ok, bidx} = BlindIndex.compute("fresh@example.test")
      assert File.exists?(bidx_dek(dir))
      assert {:ok, ^bidx} = BlindIndex.compute("fresh@example.test")
    end

    test "with the key present, registration and sign-in work", %{dir: dir} do
      email = unique_email()
      assert {:ok, %{status: :registered}} = Register.register(attrs(email), mods())
      assert File.exists?(bidx_dek(dir))

      assert {:ok, %{status: :duplicate}} = Register.register(attrs(email), mods())
      assert {:ok, _} = SignIn.authenticate(email, @password, %{credential: Credential})
    end
  end
end
