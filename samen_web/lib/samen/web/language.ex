defmodule Samen.Web.Language do
  @moduledoc """
  The language and the time zone of a page (`Samen.Languages`, `Samen.TimeZones`). Every page of the framework sets them before it is rendered:

  | Page | Whose | Set by |
  |---|---|---|
  | a tenant page | the person's own, else the default of the organization | `Samen.Web.TenantAuthz` |
  | an operator page, and a customer's page an operator looks at | the operator's own | `Samen.Web.Operator.Authz` |
  | the person's password and two-factor pages | the person's own | `Samen.Web.Auth` |
  | sign-in, sign-up, invitation | the language last chosen in this browser, else what the browser asks for; the app's time zone | the `live_session` of `samen_auth_routes` |
  | a page that is no LiveView | as a tenant page when somebody is signed in, else as sign-in | this plug |

  An app puts the plug in its `:browser` pipeline, after `fetch_session`, so that its own plain pages follow too:

      plug(Samen.Web.Language)

  A LiveView of the app in a `live_session` of its own gets them from one of the hooks above, or from
  `on_mount: [{Samen.Web.Language, :page}]` with `session: {Samen.Web.Language, :page_session, [%{}]}` when nobody has to be signed in.

  A person chooses on their profile (`Samen.Web.Settings.LanguageController`): a language only when the app offers two or more, a time zone always.
  With two languages both are read when the page is set up. With one language the time zone is read when the page first shows a time
  (`Samen.Format`), so a page that shows none reads nothing.
  """
  @behaviour Plug

  alias Samen.Identity.Reader
  alias Samen.{Languages, TimeZones}
  alias Samen.Suite.Names
  alias Samen.Web.{Auth, CurrentOrg, Mount}
  alias Samen.Web.Operator.Authz

  @session_key "samen_language"
  @page_key "samen_page_language"

  @doc false
  # The session key that holds the last language chosen in this browser. It stays when the person signs out.
  @spec session_key() :: String.t()
  def session_key, do: @session_key

  @doc false
  # Remember what was chosen in this browser; `nil` forgets it.
  @spec remember(Plug.Conn.t(), Languages.language() | nil) :: Plug.Conn.t()
  def remember(conn, nil), do: Plug.Conn.delete_session(conn, @session_key)
  def remember(conn, language), do: Plug.Conn.put_session(conn, @session_key, language)

  @doc "The `lang` of the page that is being rendered."
  @spec tag() :: String.t()
  def tag, do: Languages.tag(Languages.current())

  # -- a page that is no LiveView ---------------------------------------------------------------------------------

  @doc "`namespace:` is the app's Identity, by default the framework's."
  @impl Plug
  def init(opts), do: Keyword.get(opts, :namespace, Samen.Scopes.Identity)

  @impl Plug
  def call(conn, namespace), do: Plug.Conn.put_private(conn, :samen_language, put(fn -> of_request(conn, namespace) end))

  defp of_request(conn, namespace) do
    session = session(conn)
    if person = signed_in(session, namespace), do: Reader.of_person(mods(namespace), person), else: %{language: chosen_here(conn, session), time_zone: nil}
  end

  # a route without a pipeline has no session
  defp session(%Plug.Conn{private: %{plug_session_fetch: :done}} = conn), do: Plug.Conn.get_session(conn)
  defp session(_conn), do: %{}

  defp signed_in(session, namespace) do
    if Map.has_key?(session, Auth.session_token_key()) or Auth.authenticated?(session) do
      case Auth.resolve_principal(session, %{session: Names.resource(namespace, Session)}) do
        {:ok, %{credential_id: id}} -> {:credential, id}
        {:ok, %{user_id: id}} -> {:user, id}
        :error -> nil
      end
    end
  end

  defp mods(namespace), do: %{user: Names.resource(namespace, User), org: Names.resource(namespace, Org)}

  defp chosen_here(conn, session), do: Languages.resolve([session[@session_key], {:accept_language, conn |> Plug.Conn.get_req_header("accept-language") |> List.first()}])

  # -- a LiveView before anybody signed in -----------------------------------------------------------------------

  @doc "The session of a `live_session` whose pages are for somebody who is not signed in: `session` and the language of the browser."
  @spec page_session(Plug.Conn.t(), map()) :: map()
  def page_session(conn, session), do: Map.put(session, @page_key, chosen_here(conn, session(conn)))

  @doc "The hook that goes with `page_session/2`."
  @spec on_mount(:page, map(), map(), Phoenix.LiveView.Socket.t()) :: {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:page, _params, session, socket) do
    put(fn -> %{language: session[@page_key], time_zone: nil} end)
    {:cont, socket}
  end

  # -- a LiveView of somebody who is signed in ----------------------------------------------------------------------

  @doc false
  # The language and time zone of a tenant page, from who `Samen.Web.TenantAuthz` pinned on `socket` and the organization it opens in.
  @spec put_tenant(Phoenix.LiveView.Socket.t(), Mount.t(), map(), map()) :: Phoenix.LiveView.Socket.t()
  def put_tenant(%{assigns: assigns} = socket, mount, params, session) do
    put(fn ->
      org_id = assigns[:samen_tenant_org_id] || CurrentOrg.resolve(mount, params, session)

      case assigns[:samen_principal_ref] do
        {kind, id} when kind in [:credential, :user] and is_binary(id) -> Reader.of_person(mods_of(mount), {kind, id}, org_id)
        {:dev, id} when is_binary(id) -> Reader.of_person(mods_of(mount), {:user, id}, org_id)
        _nobody -> Reader.of_organization(mods_of(mount), org_id)
      end
    end)

    socket
  end

  @doc false
  # The language and time zone of the pages of a sign-in credential: the operator's console, a password, two-factor.
  @spec put_person(Mount.t(), {:credential | :user, String.t()} | nil) :: Languages.language()
  def put_person(mount, person), do: put(fn -> if(person, do: Reader.of_person(mods_of(mount), person), else: %{language: nil, time_zone: nil}) end)

  @doc false
  # The language and time zone of an operator's page: that of the operator, whoever's data it shows.
  @spec put_operator(Mount.t(), map()) :: Languages.language()
  def put_operator(mount, session) do
    kind = if is_nil(Mount.label(mount, :identity_namespace, nil)), do: :user, else: :credential
    put_person(mount, with(id when is_binary(id) <- Authz.principal_id(mount, session), do: {kind, id}))
  end

  defp put(reader) do
    if Languages.choice?() do
      %{language: language, time_zone: time_zone} = reader.()
      TimeZones.put(time_zone)
      Languages.put(language)
    else
      TimeZones.put(fn -> reader.().time_zone end)
      Languages.put(nil)
    end
  end

  defp mods_of(mount) do
    identity = CurrentOrg.identity_mount(mount)
    %{user: Mount.resource(identity, User), org: Mount.resource(identity, Org)}
  end
end
