defmodule Samen.Web.Auth.InvitationAcceptPageTest do
  @moduledoc """
  The accept page and its POST.

    * a GET of the link joins nobody, whichever case the token is in: a confirmed account's page names the
      organisation and shows a Join button; the join is the POST (`AccountController.accept_invite/2`, no password);
    * an accept of an account whose address was never confirmed disconnects the LiveView sockets that account's
      sessions hold open, as the reset does;
    * a raising mail adapter whose message carries the link leaves no token in the log.
  """
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog
  import Plug.Conn

  require Ash.Query

  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.Message
  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.Web.Auth.AccountController
  alias Samen.Web.Auth.InviteAcceptLive
  alias Samen.Web.Auth.SessionSockets
  alias Samen.Web.Mount
  alias Samen.Scopes.Identity

  @password "correct horse battery staple"
  @secret_key_base String.duplicate("a", 64)

  defmodule LeakyAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(%Message{}, %{action_link: link}) do
      send(Application.fetch_env!(:samen_web, :invitation_accept_page_test_pid), {:link, link})
      raise "the provider choked on #{link}"
    end
  end

  setup do
    Application.put_env(:samen_web, :invitation_accept_page_test_pid, self())
    prev_env = Application.get_env(:samen_core, :delivery_env)
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    Application.put_env(:samen_core, :delivery_env, :test)

    on_exit(fn ->
      Application.delete_env(:samen_web, :invitation_accept_page_test_pid)
      if prev_env, do: Application.put_env(:samen_core, :delivery_env, prev_env), else: Application.delete_env(:samen_core, :delivery_env)
      if prev_worker, do: Application.put_env(:samen_core, EmailWorker, prev_worker), else: Application.delete_env(:samen_core, EmailWorker)
    end)

    :ok
  end

  defp mods,
    do: %{
      invitation: Identity.Invitation,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Repo
    }

  defp unique_email, do: "accept-#{System.unique_integer([:positive])}@example.test"

  defp register!(email \\ unique_email()) do
    attrs = %{org_name: "Accept Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "L", email: email, password: @password}

    {:ok, result} =
      Register.register(attrs, %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Repo})

    Map.put(result, :email, email)
  end

  defp confirm!(result) do
    {:ok, _} =
      Samen.Identity.Confirm.consume(result.raw_verify_token, %{credential: Identity.Credential, auth_token: Identity.AuthToken, user_identity: Identity.UserIdentity, session: Identity.Session, repo: Repo})

    result
  end

  defp scope(host),
    do: %Samen.Scope{actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}

  defp invite!(host, email) do
    {:ok, inv, raw} = Invite.create(mods(), scope(host), %{email: email, role: :member})
    {inv, raw}
  end

  defp status_of(id) do
    [row] = Identity.Invitation |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
    row.status
  end

  defp memberships_in(org_id), do: Identity.Membership |> Ash.Query.filter(org_id == ^org_id) |> Ash.read!(authorize?: false) |> length()

  defp post_conn(path) do
    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

    Plug.Test.conn(:post, path)
    |> Map.put(:secret_key_base, @secret_key_base)
    |> Plug.Session.call(opts)
    |> fetch_session()
    |> put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
    |> put_private(:samen_invite_path, "/invite")
    |> put_private(:phoenix_endpoint, Samen.WebTest.HomeEndpoint)
  end

  defp location(conn), do: conn |> get_resp_header("location") |> List.first()

  describe "a GET of the link joins nobody" do
    test "a confirmed account's page names the organisation and offers Join; any number of GETs leave the invitation pending" do
      host = register!()
      guest = confirm!(register!())
      {inv, raw} = invite!(host, guest.email)
      mount = build_mount(:auth)

      for _ <- 1..3 do
        {:ok, dead} = InviteAcceptLive.mount(%{"token" => raw}, mount_session(mount), %Phoenix.LiveView.Socket{})
        assert is_nil(dead.redirected)
      end

      html = mount_smoke(InviteAcceptLive, mount, %{"token" => raw})
      assert html =~ ~s(id="invite-join-form")
      assert html =~ "Join"
      assert html =~ host.org.name
      assert status_of(inv.id) == "pending"
      assert memberships_in(host.org.id) == 1
    end

    test "the POST of the Join button joins once; the link then reads as already accepted" do
      host = register!()
      guest = confirm!(register!())
      {inv, raw} = invite!(host, guest.email)

      conn = AccountController.accept_invite(post_conn("/invite/#{raw}"), %{"token" => raw})
      assert location(conn) == "/invite/#{raw}?joined=1"
      assert status_of(inv.id) == "accepted"
      assert memberships_in(host.org.id) == 2

      html = mount_smoke(InviteAcceptLive, build_mount(:auth), %{"token" => raw})
      assert html =~ "already been accepted"
      assert location(AccountController.accept_invite(post_conn("/invite/#{raw}"), %{"token" => raw})) =~ "error=already_accepted"
      assert memberships_in(host.org.id) == 2
    end

    test "an address with no account still gets the password form, and the POST without a password asks for one" do
      host = register!()
      {inv, raw} = invite!(host, unique_email())

      html = mount_smoke(InviteAcceptLive, build_mount(:auth), %{"token" => raw})
      assert html =~ "Set a password to join"
      refute html =~ ~s(id="invite-join-form")

      conn = AccountController.accept_invite(post_conn("/invite/#{raw}"), %{"token" => raw})
      assert location(conn) =~ "error=weak_password"
      assert status_of(inv.id) == "pending"
    end
  end

  describe "the other pages of the link" do
    test "the page after a join says so" do
      html = mount_smoke(InviteAcceptLive, build_mount(:auth), %{"token" => "any", "joined" => "1"})
      assert html =~ "You&#39;re in"
      assert html =~ "you can sign in now"
    end

    test "a suspended member who opens the link sees why, on the GET, and the invitation stays pending" do
      host = register!()
      guest = confirm!(register!())
      {inv, raw} = invite!(host, guest.email)
      {:ok, _} = Invite.accept(mods(), raw)

      {inv2, raw2} = invite!(host, unique_email())
      {:ok, bidx} = Samen.Auth.BlindIndex.compute(guest.email)

      Identity.Invitation
      |> Ash.get!(inv2.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
      |> Ash.update!()

      [membership] =
        Identity.Membership
        |> Ash.Query.filter(org_id == ^host.org.id and role == :member)
        |> Ash.read!(authorize?: false)

      membership |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false) |> Ash.update!()

      html = mount_smoke(InviteAcceptLive, build_mount(:auth), %{"token" => raw2})
      assert html =~ "Your membership of this organisation is suspended"
      refute html =~ ~s(id="invite-join-form")
      assert status_of(inv2.id) == "pending"
      assert status_of(inv.id) == "accepted"
    end
  end

  describe "an accept of an account whose address was never confirmed" do
    test "disconnects the sockets of that account's sessions, and only those" do
      host = register!()
      squatter = register!()
      other = confirm!(register!())

      mine = live_session!(squatter.credential.id)
      theirs = live_session!(other.credential.id)
      topic = SessionSockets.live_socket_id(mine.token_digest)
      other_topic = SessionSockets.live_socket_id(theirs.token_digest)
      Samen.WebTest.HomeEndpoint.subscribe(topic)
      Samen.WebTest.HomeEndpoint.subscribe(other_topic)

      {_inv, raw} = invite!(host, squatter.email)
      conn = AccountController.accept_invite(post_conn("/invite/#{raw}"), %{"token" => raw, "accept" => %{"password" => "a different passphrase"}})

      assert location(conn) == "/invite/#{raw}?joined=1"
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
      refute_receive %Phoenix.Socket.Broadcast{topic: ^other_topic}, 0
    end

    test "control: an accept of a confirmed account revokes nothing and disconnects nothing" do
      host = register!()
      guest = confirm!(register!())
      session = live_session!(guest.credential.id)
      topic = SessionSockets.live_socket_id(session.token_digest)
      Samen.WebTest.HomeEndpoint.subscribe(topic)

      {_inv, raw} = invite!(host, guest.email)
      conn = AccountController.accept_invite(post_conn("/invite/#{raw}"), %{"token" => raw})

      assert location(conn) == "/invite/#{raw}?joined=1"
      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic}, 0
    end
  end

  describe "a mail adapter that raises" do
    test "the log names the exception, never its message: no token in it" do
      host = register!()
      Application.delete_env(:samen_core, :delivery_provider)
      Application.put_env(:samen_core, :delivery_env, :prod)
      Application.put_env(:samen_core, EmailWorker, adapter: LeakyAdapter, adapter_config: %{})

      log =
        capture_log(fn ->
          assert {:error, :provider_refused} = Invite.create(mods(), scope(host), %{email: unique_email(), role: :member})
        end)

      assert_receive {:link, link}
      token = link |> String.split("/") |> List.last()
      assert byte_size(token) == 43
      refute log =~ token
      assert log =~ "RAISED"
      assert log =~ "RuntimeError"
    end
  end

  defp live_session!(credential_id) do
    Identity.Session
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:token_digest, :crypto.strong_rand_bytes(16) |> Base.encode16())
    |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.utc_now() |> DateTime.add(60, :day))
    |> Ash.create!()
  end
end
