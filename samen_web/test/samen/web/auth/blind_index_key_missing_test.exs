defmodule Samen.Web.Auth.BlindIndexKeyMissingTest do
  @moduledoc """
  A blind-index key that is missing from the key store is never replaced while the host holds blind-index values:
  every stored index was computed under that key, so a key is created only where no registered column holds a value.

  Against the samen_web test host's operator Identity mount (the real `Credential` / `AuthToken` tables):

    * credential exists, key deleted: `BlindIndex.compute/1` is `{:error, :key_missing}`, no key is created, a
      registration with the same email fails and creates nothing, sign-in keeps its generic answer, and every
      refusal is reported without the email and without the key's name
    * controls: with no credential at all the key is created; with the key present everything works
  """
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog
  import Plug.Conn

  alias Samen.Auth.BlindIndex
  alias Samen.Identity.Register
  alias Samen.Identity.SignIn
  alias Samen.Kms.FileBacked
  alias Samen.Scopes.Identity.AuthToken
  alias Samen.Scopes.Identity.Credential
  alias Samen.Scopes.Identity.Membership
  alias Samen.Scopes.Identity.Org
  alias Samen.Scopes.Identity.Session
  alias Samen.Web.Auth.AccountController
  alias Samen.Web.Auth.SessionController
  alias Samen.Web.Mount
  alias Samen.Scopes.Identity.User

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

  # A registered blind-index column on a resource that has no Postgres repo: the guard cannot ask it.
  defmodule NoRepoBidx do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Ets

    attributes do
      uuid_primary_key(:id)
      attribute(:email_bidx, :string)
    end
  end

  # A registered column whose table does not exist (a database not yet migrated).
  defmodule MissingTableBidx do
    use Ash.Resource, domain: nil, data_layer: AshPostgres.DataLayer

    postgres do
      table("no_such_table_for_the_guard")
      repo(Samen.WebTest.Repo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:email_bidx, :string)
    end
  end

  # A registered column whose table name is not a plain identifier.
  defmodule RefusedIdentifierBidx do
    use Ash.Resource, domain: nil, data_layer: AshPostgres.DataLayer

    postgres do
      table("Bad Table; drop")
      repo(Samen.WebTest.Repo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:email_bidx, :string)
    end
  end

  defp prod, do: fn -> :prod end
  defp dev, do: fn -> :dev end

  describe "what the guard cannot ask" do
    test "a column on a resource with no repo is unknown: production refuses with its own cause, development creates", %{dir: dir} do
      opts = [resources: [NoRepoBidx]]

      log =
        capture_log(fn -> assert {:error, :blind_index_columns_unknown} = BlindIndex.ensure_bidx_key(prod(), opts) end)

      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      assert log =~ "cause=blind_index_columns_unknown"
      refute log =~ "key_missing"
      refute log =~ "sys:bidx"

      assert :ok = BlindIndex.ensure_bidx_key(dev(), opts)
      assert File.exists?(bidx_dek(dir))
    end

    test "a host that registers no blind-index column is unknown: production refuses with its own cause, development creates", %{dir: dir} do
      opts = [resources: [Samen.Scopes.Identity.Org]]

      capture_log(fn -> assert {:error, :blind_index_columns_unknown} = BlindIndex.ensure_bidx_key(prod(), opts) end)
      refute File.exists?(bidx_dek(dir))

      assert :ok = BlindIndex.ensure_bidx_key(dev(), opts)
      assert File.exists?(bidx_dek(dir))
    end

    test "a value in one column is a lost key even when another column cannot be asked", %{dir: dir} do
      {:ok, %{status: :registered}} = Register.register(attrs(unique_email()), mods())
      File.rm!(bidx_dek(dir))

      capture_log(fn ->
        assert {:error, :key_missing} = BlindIndex.ensure_bidx_key(prod(), resources: [NoRepoBidx, Credential])
      end)
    end

    test "with the key present nothing is asked, in production too", %{dir: dir} do
      assert :ok = BlindIndex.ensure_bidx_key(dev(), resources: [NoRepoBidx])
      assert :ok = BlindIndex.ensure_bidx_key(prod(), resources: [NoRepoBidx])
      assert File.exists?(bidx_dek(dir))
    end
  end

  describe "a release resolves the registered columns from the host's domains" do
    setup do
      saved = Application.fetch_env(:samen_core, :host_domains)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:samen_core, :host_domains, v)
          :error -> Application.delete_env(:samen_core, :host_domains)
        end
      end)

      email = unique_email()
      {:ok, %{status: :registered}} = Register.register(attrs(email), mods())
      :ok
    end

    setup %{dir: dir} do
      File.rm!(bidx_dek(dir))
      :ok
    end

    test "a list that names the Identity domain finds the stored values and refuses", %{dir: dir} do
      Application.put_env(:samen_core, :host_domains, [Ash.Resource.Info.domain(Credential)])

      for env <- [prod(), dev()] do
        capture_log(fn -> assert {:error, :key_missing} = BlindIndex.ensure_bidx_key(env, otp_app: :samen_core) end)
      end

      refute File.exists?(bidx_dek(dir))
    end

    test "a list that lacks the Identity domain finds nothing: production refuses", %{dir: dir} do
      Application.put_env(:samen_core, :host_domains, [Samen.WebTest.Billing])

      capture_log(fn ->
        assert {:error, :blind_index_columns_unknown} = BlindIndex.ensure_bidx_key(prod(), otp_app: :samen_core)
      end)

      refute File.exists?(bidx_dek(dir))
    end
  end

  describe "a new production deployment" do
    setup do
      saved = Application.fetch_env(:samen_core, :host_domains)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:samen_core, :host_domains, v)
          :error -> Application.delete_env(:samen_core, :host_domains)
        end
      end)

      :ok
    end

    test "with the app's domains listed and every registered column empty, the key is created", %{dir: dir} do
      Application.put_env(:samen_core, :host_domains, [Ash.Resource.Info.domain(Credential)])
      assert counts() == %{Org => 0, Credential => 0, User => 0, Membership => 0, AuthToken => 0}
      refute File.exists?(bidx_dek(dir))

      assert :ok = BlindIndex.ensure_bidx_key(prod(), otp_app: :samen_core)
      assert File.exists?(bidx_dek(dir))
    end
  end

  defmodule DoubleRepo do
    @moduledoc false
    # A repo that answers from the test process: the answer to `query/2` is in the process dictionary.
    def get_dynamic_repo, do: Process.get(:double_started, self())

    def query(sql, params) do
      send(self(), {:double_query, sql, params})

      case Process.get(:double_answer) do
        {:raise, error} -> raise error
        answer -> answer
      end
    end
  end

  # A registered column on the double's repo, in a schema of its own.
  defmodule DoubleBidx do
    use Ash.Resource, domain: nil, data_layer: AshPostgres.DataLayer

    postgres do
      table("double_bidx")
      schema("double_schema")
      repo(Samen.Web.Auth.BlindIndexKeyMissingTest.DoubleRepo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:email_bidx, :string)
    end
  end

  describe "each column is asked of its own resource's write repo" do
    test "the resource's repo says a value exists while the real repo holds none: refused", %{dir: dir} do
      Process.put(:double_answer, {:ok, %{num_rows: 1}})
      assert counts() == %{Org => 0, Credential => 0, User => 0, Membership => 0, AuthToken => 0}

      capture_log(fn -> assert {:error, :key_missing} = BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx]) end)

      assert_received {:double_query, sql, []}
      assert sql == "SELECT 1 FROM double_schema.double_bidx WHERE email_bidx IS NOT NULL LIMIT 1"
      refute File.exists?(bidx_dek(dir))
    end

    test "the resource's repo says none while the real repo holds a credential: created", %{dir: dir} do
      {:ok, %{status: :registered}} = Register.register(attrs(unique_email()), mods())
      File.rm!(bidx_dek(dir))
      Process.put(:double_answer, {:ok, %{num_rows: 0}})

      assert :ok = BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx])
      assert File.exists?(bidx_dek(dir))
    end

    test "a connection error from the repo is :unavailable and creates no key", %{dir: dir} do
      Process.put(:double_answer, {:error, %DBConnection.ConnectionError{message: "refused", severity: :error, reason: :error}})

      log = capture_log(fn -> assert {:error, :unavailable} = BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx]) end)
      assert log =~ "cause=unavailable"
      refute File.exists?(bidx_dek(dir))
    end

    test "a raised database error, a refused checkout and a repo that is not started are :unavailable", %{dir: dir} do
      capture_log(fn ->
        Process.put(:double_answer, {:raise, %Postgrex.Error{postgres: %{code: :undefined_table, pg_code: "42P01", message: "x", severity: "ERROR"}}})
        assert {:error, :unavailable} = BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx])

        Process.put(:double_answer, {:raise, %DBConnection.OwnershipError{message: "cannot find ownership process"}})
        assert {:error, :unavailable} = BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx])

        Process.put(:double_started, :no_such_repo_process)
        Process.put(:double_answer, {:ok, %{num_rows: 0}})
        assert {:error, :unavailable} = BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx])
      end)

      refute File.exists?(bidx_dek(dir))
    end

    test "an exception that is none of those is not caught", %{dir: _dir} do
      Process.put(:double_answer, {:raise, %RuntimeError{message: "something else"}})
      assert_raise RuntimeError, "something else", fn -> BlindIndex.ensure_bidx_key(dev(), resources: [DoubleBidx]) end
    end
  end

  describe "the framework's own list of stopped addresses, under the same key" do
    @stopped "INSERT INTO dlv_stopped_address (dlv_org_id, dlv_person_id, dlv_fingerprint) VALUES (gen_random_uuid(), gen_random_uuid(), $1)"

    test "a fingerprint in it is a lost key; a row without one, and a database without the table, are not", %{dir: dir} do
      Repo.query!(@stopped, [nil])
      assert :ok = BlindIndex.ensure_bidx_key(dev(), resources: [Credential])
      File.rm!(bidx_dek(dir))

      Repo.query!(@stopped, ["F"])
      capture_log(fn -> assert {:error, :key_missing} = BlindIndex.ensure_bidx_key(dev(), resources: [Credential]) end)
      refute File.exists?(bidx_dek(dir))

      Repo.query!("DROP TABLE dlv_stopped_address")
      assert :ok = BlindIndex.ensure_bidx_key(dev(), resources: [Credential])
      assert File.exists?(bidx_dek(dir))
    end
  end

  describe "a database that cannot answer" do
    test "a missing table is :unavailable, reported, and no key is created", %{dir: dir} do
      log =
        capture_log(fn ->
          assert {:error, :unavailable} = BlindIndex.ensure_bidx_key(dev(), resources: [MissingTableBidx])
        end)

      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      assert log =~ "cause=unavailable"
    end

    test "a table name that is not a plain identifier is :unavailable and nothing is run", %{dir: dir} do
      capture_log(fn ->
        assert {:error, :unavailable} = BlindIndex.ensure_bidx_key(dev(), resources: [RefusedIdentifierBidx])
      end)

      refute File.exists?(bidx_dek(dir))
    end

    test "control: the same call over the real tables creates the key when they hold no value", %{dir: dir} do
      assert :ok = BlindIndex.ensure_bidx_key(dev(), resources: [Credential, AuthToken])
      assert File.exists?(bidx_dek(dir))
    end
  end

  defmodule ScriptedKms do
    @moduledoc false
    @behaviour Samen.Kms
    alias Samen.Kms.FileBacked, as: F

    @impl true
    def attest(subject) do
      case Process.get(:attest_script, []) do
        [answer | rest] ->
          Process.put(:attest_script, rest)
          answer

        [] ->
          F.attest(subject)
      end
    end

    @impl true
    def generate_subject_key(subject) do
      send(self(), {:generate_subject_key, subject})
      F.generate_subject_key(subject)
    end

    @impl true
    defdelegate unwrap(s), to: F
    @impl true
    defdelegate shred(s), to: F
    @impl true
    defdelegate backups_disabled?(), to: F
    @impl true
    defdelegate key_material_present?(s), to: F
    @impl true
    defdelegate pseudonym(a, b), to: F
  end

  describe "the store is asked once more before the refusal" do
    setup %{dir: dir} do
      {:ok, %{status: :registered}} = Register.register(attrs(unique_email()), mods())
      File.rm!(bidx_dek(dir))
      Application.put_env(:samen_core, :kms_adapter, ScriptedKms)
      :ok
    end

    test "a key that appeared meanwhile is used: ok, no report, nothing created" do
      Process.put(:attest_script, [{:ok, %{state: :absent}}, {:ok, %{state: :active}}])

      log = capture_log(fn -> assert :ok = BlindIndex.ensure_bidx_key() end)
      refute log =~ "blind_index_key"
      refute_received {:generate_subject_key, _}
    end

    test "a tombstone found meanwhile is :shredded, and an error found meanwhile is handed through" do
      Process.put(:attest_script, [{:ok, %{state: :absent}}, {:ok, %{state: :shredded}}])
      assert {:error, :shredded} = BlindIndex.ensure_bidx_key()

      Process.put(:attest_script, [{:ok, %{state: :absent}}, {:error, :unavailable}])
      capture_log(fn -> assert {:error, :unavailable} = BlindIndex.ensure_bidx_key() end)
      refute_received {:generate_subject_key, _}
    end

    test "control: a key still absent at the second look is :key_missing" do
      Process.put(:attest_script, [{:ok, %{state: :absent}}, {:ok, %{state: :absent}}])
      capture_log(fn -> assert {:error, :key_missing} = BlindIndex.ensure_bidx_key() end)
      refute_received {:generate_subject_key, _}
    end
  end

  describe "a store that cannot answer" do
    defmodule Down do
      @moduledoc false
      def attest(_), do: {:error, :unavailable}
    end

    test "the error is handed through and no key is created", %{dir: dir} do
      Application.put_env(:samen_core, :kms_adapter, Down)

      log = capture_log(fn -> assert {:error, :unavailable} = BlindIndex.ensure_bidx_key() end)
      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      assert log =~ "cause=unavailable"
    end
  end

  describe "through the controllers, with a credential present and the key removed" do
    setup %{dir: dir} do
      email = unique_email()
      {:ok, %{status: :registered}} = Register.register(attrs(email), mods())
      File.rm!(bidx_dek(dir))
      %{email: email}
    end

    defp arc_conn(method, path) do
      opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

      Plug.Test.conn(method, path)
      |> Map.put(:secret_key_base, String.duplicate("a", 64))
      |> Map.put(:remote_ip, {203, 0, 113, 7})
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
      |> put_private(:samen_login_path, "/login")
      |> put_private(:samen_signup_path, "/signup")
    end

    test "POST /login keeps its generic answer, opens no session, and reports without a value", %{dir: dir, email: email} do
      sessions = Ash.count!(Session, authorize?: false)

      log =
        capture_log(fn ->
          conn =
            arc_conn(:post, "/login")
            |> SessionController.create(%{"login" => %{"email" => email, "password" => @password}})

          assert conn |> get_resp_header("location") |> List.first() == "/login?error=1"
        end)

      assert Ash.count!(Session, authorize?: false) == sessions
      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      assert log =~ "cause=key_missing"
      refute log =~ email
      refute log =~ @password
      refute log =~ "sys:bidx"
    end

    test "POST /signup with an existing email creates no account, no org, no credential row", %{dir: dir, email: email} do
      before = counts()

      log =
        capture_log(fn ->
          conn =
            arc_conn(:post, "/signup")
            |> AccountController.register(%{
              "registration" => %{
                "org_name" => "Key Missing Co",
                "email" => email,
                "password" => @password
              }
            })

          assert conn |> get_resp_header("location") |> List.first() == "/signup?error=1"
        end)

      assert counts() == before
      refute File.exists?(bidx_dek(dir))
      assert log =~ "write=blind_index_key"
      refute log =~ email
    end
  end

  describe "through the controllers, control: the key present" do
    test "POST /login with the right password is not the generic refusal" do
      email = unique_email()
      {:ok, %{status: :registered}} = Register.register(attrs(email), mods())

      conn =
        arc_conn(:post, "/login")
        |> SessionController.create(%{"login" => %{"email" => email, "password" => @password}})

      refute conn |> get_resp_header("location") |> List.first() == "/login?error=1"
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
