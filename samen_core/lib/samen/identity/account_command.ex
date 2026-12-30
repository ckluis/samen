defmodule Samen.Identity.AccountCommand do
  @moduledoc """
  The server commands that make an account, or set its password, without mail, over `Samen.Identity.AccountCreate`
  and the reset path's own password change:

    * `account_create/4` — `<email> [--name N] [--org ORG_NAME] [--password-stdin]`;
    * `account_password/4` — `<email> [--password-stdin]`: a new password for an existing account;
    * `demo_account/4` — the fixed demo identity (`demo@example.com`, "Demo Owner", "Demo Company") with a generated
      password; `--new-password` sets a new one; `--setup` is the call `mix setup` makes and acts in development only.
      It acts only on an account a server command created (its creation audit row says `by=server_command`);
    * `operator_create/4` — `<email> [--password-stdin]`: the person who runs the deployment can sign in to the operator
      console. It makes the operator organisation when it does not exist (the id the app's configuration names), then
      either an account that belongs to that organisation and to no other, or, for an address that already has an account,
      the membership in the operator organisation alone (the password and every other membership stay). An address that
      already holds it is told so and nothing changes.

    * `member_add/4` — `<email> --org <slug-or-id> --role <role> [--password-stdin]`: a person joins an organisation that
      exists, with no mail and no invitation (the way in for a deployment that sends none,
      `Samen.Delivery.MailDeclaredNone`). An address with no account gets an account that belongs to that organisation
      and to no other, with a generated password printed once (or the one on standard input); an address whose account
      is confirmed gets the membership, and keeps its password, its identities and its other memberships. An account
      whose address is not confirmed is refused with the line that names `account.password`; a suspended membership is
      refused and not reactivated; an active membership in any role is told so and nothing changes.

      The role is required and must be in the role list (`Samen.Scope.Role.all/0`). A server command is the operator
      and stands where the organisation's owner stands in `Samen.Policy.ManageRole`: it may grant a role strictly below
      owner (`admin`, `member`, `viewer`). No actor can grant `owner` in the app (nobody out-ranks it), so `--role
      owner` is accepted only when it is given explicitly and the organisation has no active owner (the one organisation
      nobody in the app can repair); an organisation that has an owner is refused.

    * `account_connect/4` — `<email> --org <slug-or-id> [--user USER_ID] [--password-stdin] [--apply]`: the person of a user the
      organisation already has can sign in, with the role and the history that user has (`Samen.Identity.AccountConnect`).
      Without `--apply` it changes nothing and says which user it found. It refuses unless exactly one user of the
      organisation has the address, or `--user` names one. No line it prints holds the address.

  The generated app's mix tasks parse nothing themselves: they call these with the app's identity mods and an `io`
  map (`:stdin`, a zero-arity function returning the password read from standard input, and `:out` / `:err`, one-line
  writers) and exit with the returned code. A password is never taken from an argument (arguments show in the process
  list); `--password-stdin` reads the first line of standard input, so pipe the password in (there is no prompt: a
  terminal would echo it). Neither a password hash nor a token is printed or logged. A generated password is printed
  once, in the single line that starts with `password:`.

  A server-set password revokes every session of the account. A page that is open stays connected until it next
  loads: the command runs in another process than the server, so no socket is closed from here.
  `opts[:env_reader]` (default `&Mix.env/0`) is the environment seam, as in `Samen.Kms.prod?/1`: with no Mix (a release)
  the environment counts as production. `opts[:form]` (`:mix`, the default, or `:release`) names the form of a next step a
  message points at: `mix <app>.account.password <email>` for the mix tasks, `bin/<app> eval '<App>.Release.account_password(["<email>"])'`
  for the generated release functions.
  """

  alias Samen.Auth.PasswordPolicy
  alias Samen.Identity.AccountConnect
  alias Samen.Identity.AccountCreate
  alias Samen.Identity.AccountRef
  alias Samen.Identity.Reset
  alias Samen.RowSecurity

  @demo_email "demo@example.com"
  @demo_name "Demo Owner"
  @demo_org "Demo Company"
  @default_org "My Organisation"
  @operator_role :owner
  @by "by=server_command"

  @type io :: %{required(:stdin) => (-> String.t() | nil), required(:out) => (String.t() -> any()), required(:err) => (String.t() -> any())}

  @doc """
  The identity resources a mount named `namespace` (a host's `Operator` module) holds, as `AccountCreate` takes them.
  """
  @spec mods(module(), module()) :: map()
  def mods(namespace, repo) do
    for {key, name} <- [
          org: Org,
          credential: Credential,
          user: User,
          membership: Membership,
          auth_token: AuthToken,
          user_identity: UserIdentity,
          session: Session
        ],
        into: %{repo: repo},
        do: {key, Samen.Suite.Names.resource(namespace, name)}
  end

  @doc "Standard input, output and error as the commands' `io` map: the password is the first line of standard input."
  @spec stdio() :: io()
  def stdio do
    %{
      stdin: fn ->
        case IO.read(:stdio, :line) do
          line when is_binary(line) -> line
          _ -> nil
        end
      end,
      out: &IO.puts/1,
      err: &IO.puts(:stderr, &1)
    }
  end

  @doc "The fixed address of the demo account."
  @spec demo_email() :: String.t()
  def demo_email, do: @demo_email

  @doc """
  The environment `reader` names, or `:prod` when Mix is not loaded (as in a release: the guard arms rather than
  admitting; the `Samen.Kms.prod?/1` rule).
  """
  @spec env((-> atom())) :: atom()
  def env(reader) do
    if Code.ensure_loaded?(Mix), do: reader.(), else: :prod
  end

  @doc """
  `mix <app>.account.create`. `opts[:signin_path]` (default `/login`) is printed with the email. Returns the exit code.
  """
  @spec account_create([String.t()], map(), io(), keyword()) :: 0 | 1
  def account_create(argv, mods, io, opts \\ []) do
    switches = [name: :string, org: :string, password_stdin: :boolean]

    case OptionParser.parse(argv, strict: switches) do
      {parsed, [email], []} ->
        create(email, parsed, mods, io, opts)

      _ ->
        refuse(io, "usage: account.create <email> [--name NAME] [--org ORG_NAME] [--password-stdin]")
    end
  end

  @doc """
  `mix <app>.account.password`: a new password for an existing account, generated and printed once, or read from
  standard input with `--password-stdin`. An unknown address is refused (one line, exit 1). Every session of the account
  is revoked; the audit row says `by=server_command`.
  """
  @spec account_password([String.t()], map(), io(), keyword()) :: 0 | 1
  def account_password(argv, mods, io, _opts \\ []) do
    case OptionParser.parse(argv, strict: [password_stdin: :boolean]) do
      {parsed, [email], []} ->
        case AccountCreate.credential_id(email, mods) do
          nil -> refuse(io, "no account has that address; nothing was changed")
          id -> set_password(id, email, parsed, mods, io)
        end

      _ ->
        refuse(io, "usage: account.password <email> [--password-stdin]")
    end
  end

  @doc """
  `mix <app>.operator.create`. `opts[:operator_org_id]` is the id the app's configuration names for the operator
  organisation (without it the command refuses and writes nothing), `opts[:operator_org_name]` its name when it is made,
  `opts[:signin_path]` (default `/login`) is printed. The person holds the owner role of the operator organisation, which
  the operator authority accepts. The account is made with `Samen.Identity.AccountCreate` (`opts[:into]`), the existing
  one is joined with `AccountCreate.join/4`. Returns the exit code.
  """
  @spec operator_create([String.t()], map(), io(), keyword()) :: 0 | 1
  def operator_create(argv, mods, io, opts \\ []) do
    case OptionParser.parse(argv, strict: [password_stdin: :boolean]) do
      {parsed, [email], []} ->
        case Keyword.get(opts, :operator_org_id) do
          id when is_binary(id) and id != "" -> operator_for(email, parsed, id, mods, io, opts)
          _ -> refuse(io, "the app's configuration names no operator organisation (operator_org_id); nothing was changed")
        end

      _ ->
        refuse(io, "usage: operator.create <email> [--password-stdin]")
    end
  end

  defp operator_for(email, parsed, org_id, mods, io, opts) do
    name = Keyword.get(opts, :operator_org_name, "Operator")
    signin = Keyword.get(opts, :signin_path, "/login")

    case check_address(email) do
      :ok ->
        if AccountCreate.credential_id(email, mods),
          do: operator_existing(email, org_id, name, mods, io, signin, form(opts)),
          else: operator_new(email, parsed, org_id, name, mods, io, signin)

      {:error, reason} ->
        refuse(io, describe(reason))
    end
  end

  # The password is settled before anything is written, so a refused password leaves no organisation behind.
  defp operator_new(email, parsed, org_id, name, mods, io, signin) do
    with {:ok, password, generated?} <- password(parsed, io),
         {:ok, org} <- AccountCreate.ensure_org(mods, org_id, name),
         attrs = %{email: email, password: password, org_name: org.name},
         {:ok, _rows} <- AccountCreate.create(attrs, mods, into: %{org: org, role: @operator_role}) do
      io.out.("operator account created, a member of the operator organisation only")
      io.out.("email: #{email}")
      if generated?, do: io.out.("password: #{password}"), else: io.out.("password: the one read from standard input")
      io.out.("sign in at: #{signin} (the console is at /operator/accounts)")
      0
    else
      {:error, reason} -> refuse(io, describe(reason))
    end
  end

  defp operator_existing(email, org_id, name, mods, io, signin, form) do
    with :ok <- joinable(email, org_id, mods),
         {:ok, org} <- AccountCreate.ensure_org(mods, org_id, name),
         {:ok, result} <- AccountCreate.join(email, org, @operator_role, mods) do
      operator_existing_done(result, email, io, signin)
    else
      {:error, reason} -> refuse(io, describe(reason, form))
    end
  end

  # An address nobody proved is refused before the operator organisation is made (the organisation's own members are
  # judged by `join/4`).
  defp joinable(email, _org_id, mods), do: AccountCreate.check_joinable(email, mods)

  defp operator_existing_done(:added, email, io, signin) do
    io.out.("#{String.trim(email)} was added to the operator organisation; the password and every other membership are unchanged")
    io.out.("its open sessions reach the console at their next request, with no new sign-in; or sign in at: #{signin} (the console is at /operator/accounts)")
    0
  end

  defp operator_existing_done(:already_member, email, io, _signin) do
    io.out.("#{String.trim(email)} is already an operator; nothing was changed")
    0
  end

  @doc """
  `mix <app>.member.add`. `opts[:signin_path]` (default `/login`) is printed with a new account. Returns the exit code.
  """
  @spec member_add([String.t()], map(), io(), keyword()) :: 0 | 1
  def member_add(argv, mods, io, opts \\ []) do
    switches = [org: :string, role: :string, password_stdin: :boolean]

    case OptionParser.parse(argv, strict: switches) do
      {parsed, [email], []} ->
        with :ok <- check_address(email),
             {:ok, role} <- member_role(parsed[:role]),
             {:ok, org} <- find_org(mods, parsed[:org]) do
          locked_for_owner(mods, org, role, opts, io, fn ->
            case owner_rule(role, org, mods) do
              :ok -> member_for(email, org, role, parsed, mods, io, opts)
              {:error, reason} -> refuse(io, member_describe(reason))
            end
          end)
        else
          {:error, reason} -> refuse(io, member_describe(reason))
        end

      _ ->
        refuse(io, "usage: member.add <email> --org <slug-or-id> --role <role> [--password-stdin]")
    end
  end

  # The "no active owner" check and the write are one step under a lock on the organisation (a session advisory lock on
  # one connection, held through the whole command), so two commands that give `owner` to one organisation run one
  # after the other and the second finds the first's owner. `opts[:after_org_lock]` is a TEST-ONLY seam.
  defp locked_for_owner(mods, org, :owner, opts, io, fun) do
    mods.repo.checkout(fn ->
      # the try form: another command that holds the organisation's lock is told so, never waited for
      %{rows: [[got?]]} = mods.repo.query!("SELECT pg_try_advisory_lock(hashtextextended($1, 2))", [org.id])

      if got? do
        try do
          case Keyword.get(opts, :after_org_lock) do
            hook when is_function(hook, 0) -> hook.()
            _ -> :ok
          end

          fun.()
        after
          mods.repo.query!("SELECT pg_advisory_unlock(hashtextextended($1, 2))", [org.id])
        end
      else
        refuse(io, "another member.add is giving a role to this organisation right now; run this one again in a moment; nothing was changed")
      end
    end)
  end

  defp locked_for_owner(_mods, _org, _role, _opts, _io, fun), do: fun.()

  defp member_role(nil), do: {:error, :role_required}

  defp member_role(name) do
    case Enum.find(Samen.Scope.Role.all(), &(Atom.to_string(&1) == name)) do
      nil -> {:error, :bad_role}
      role -> {:ok, role}
    end
  end

  # The organisation by id or by slug. A UUID names an id only: a slug that holds one is a reference to another tenant.
  defp find_org(_mods, ref) when ref in [nil, ""], do: {:error, :org_required}

  defp find_org(mods, ref) do
    RowSecurity.across("a command names the organization by its address", fn ->
      require Ash.Query
      ref = String.trim(ref)

      query =
        case AccountRef.uuid(ref) do
          nil -> Ash.Query.filter(mods.org, slug == ^ref)
          id -> Ash.Query.filter(mods.org, id == ^id)
        end

      # authz-scope: server command, keyed on the one organisation the operator names (<=1 row)
      case query |> Ash.Query.limit(1) |> Ash.read(authorize?: false) do
        {:ok, [org]} -> {:ok, org}
        {:ok, []} -> {:error, :org_not_found}
        {:error, _} -> {:error, :unavailable}
      end
    end)
  end

  # No actor out-ranks `owner` (`Samen.Policy.ManageRole`): it is granted by a server command only, and only to an
  # organisation with no active owner.
  defp owner_rule(:owner, org, mods) do
    RowSecurity.across("a command works on the organization it names", fn ->
      require Ash.Query
      org_id = org.id

      mods.membership
      |> Ash.Query.filter(org_id == ^org_id and role == :owner and status == "active")
      |> Ash.Query.ensure_selected([:id])
      |> Ash.Query.limit(1)
      # authz-scope: server command, the organisation the operator named (<=1 row)
      |> Ash.read!(authorize?: false)
      |> case do
        [] -> :ok
        [_owner] -> {:error, :owner_exists}
      end
    end)
  end

  defp owner_rule(_role, _org, _mods), do: :ok

  defp member_for(email, org, role, parsed, mods, io, opts) do
    if AccountCreate.credential_id(email, mods),
      do: member_existing(email, org, role, mods, io),
      else: member_new(email, org, role, parsed, mods, io, opts)
  end

  defp member_new(email, org, role, parsed, mods, io, opts) do
    with {:ok, password, generated?} <- password(parsed, io),
         attrs = %{email: email, password: password, org_name: org.name},
         {:ok, _rows} <- AccountCreate.create(attrs, mods, into: %{org: org, role: role}) do
      io.out.("account created, a member of organisation #{org.id} as #{role} and of no other")
      io.out.("email: #{String.trim(email)}")
      if generated?, do: io.out.("password: #{password}"), else: io.out.("password: the one read from standard input")
      io.out.("sign in at: #{Keyword.get(opts, :signin_path, "/login")}")
      0
    else
      {:error, reason} -> refuse(io, member_describe(reason))
    end
  end

  defp member_existing(email, org, role, mods, io) do
    with :ok <- AccountCreate.check_joinable(email, mods),
         {:ok, result} <- AccountCreate.join(email, org, role, mods, any_role: true) do
      case result do
        :added ->
          io.out.("#{String.trim(email)} was added to organisation #{org.id} as #{role}; the password and every other membership are unchanged")
          0

        :already_member ->
          io.out.("#{String.trim(email)} is already a member of organisation #{org.id}; nothing was changed")
          0
      end
    else
      {:error, reason} -> refuse(io, member_describe(reason))
    end
  end

  defp member_describe(:role_required), do: "give the role with --role (one of: #{Enum.join(Samen.Scope.Role.all(), ", ")}); nothing was changed"
  defp member_describe(:bad_role), do: "that role is not in the role list (#{Enum.join(Samen.Scope.Role.all(), ", ")}); nothing was changed"
  defp member_describe(:org_required), do: "give the organisation with --org (its slug or id); nothing was changed"
  defp member_describe(:org_not_found), do: "no organisation has that slug or id; nothing was changed"
  defp member_describe(:unavailable), do: "the organisation could not be read; nothing was changed"

  defp member_describe(:owner_exists),
    do: "that organisation has an owner; the owner role is given by this command only to an organisation with none; nothing was changed"

  defp member_describe(:suspended_member),
    do: "that account's membership of this organisation is not active (suspended or invited); it was not changed; reactivate it in the app"

  defp member_describe(reason), do: describe(reason)

  @doc """
  `mix <app>.account.connect`. `opts[:signin_path]` (default `/login`) is printed after the change. Returns the exit code: 0 for a dry run
  that found one user, for the change, and for a user who already signs in with the address.
  """
  @spec account_connect([String.t()], map(), io(), keyword()) :: 0 | 1
  def account_connect(argv, mods, io, opts \\ []) do
    switches = [org: :string, user: :string, password_stdin: :boolean, apply: :boolean]

    with {parsed, [email], []} <- OptionParser.parse(argv, strict: switches),
         :ok <- check_address(email),
         {:ok, user_id} <- user_ref(parsed[:user]),
         {:ok, org} <- find_org(mods, parsed[:org]),
         opts = Keyword.put(opts, :user_id, user_id),
         {:ok, found} <- AccountConnect.find(email, org.id, mods, opts) do
      if parsed[:apply], do: connect(email, org, found, parsed, mods, io, opts), else: connect_dry_run(org, found, io)
    else
      {:error, :already_connected} ->
        io.out.("that address already signs in as that user; nothing was changed")
        0

      {:error, reason} ->
        refuse(io, connect_describe(reason, form(opts)))

      _ ->
        refuse(io, "usage: account.connect <email> --org <slug-or-id> [--user USER_ID] [--password-stdin] [--apply]")
    end
  end

  defp user_ref(nil), do: {:ok, nil}
  defp user_ref(ref), do: if(id = AccountRef.uuid(String.trim(ref)), do: {:ok, id}, else: {:error, :bad_user})

  defp connect_dry_run(org, found, io) do
    io.out.("dry run: user #{found.user_id} of organisation #{org.id}, role #{found.role}, has no sign-in")

    io.out.(
      if found.account == :new,
        do: "with --apply the address gets an account with a password and signs in as this user",
        else: "with --apply the account the address has signs in as this user; its password stays"
    )

    unlisted_line(found, io)
    io.out.("nothing was changed; run it again with --apply")
    0
  end

  defp connect(email, org, found, parsed, mods, io, opts) do
    with {:ok, password, generated?} <- if(found.account == :new, do: password(parsed, io), else: {:ok, nil, nil}),
         {:ok, done} <- AccountConnect.connect(email, org.id, password, mods, opts) do
      io.out.("connected: the address signs in as user #{done.user_id} of organisation #{org.id}, role #{done.role}")

      cond do
        done.account != :new -> io.out.("password: unchanged, the one the account has")
        generated? -> io.out.("password: #{password}")
        true -> io.out.("password: the one read from standard input")
      end

      unlisted_line(done, io)
      io.out.("sign in at: #{Keyword.get(opts, :signin_path, "/login")}")
      0
    else
      {:error, reason} -> refuse(io, connect_describe(reason, form(opts)))
    end
  end

  # `Samen.Identity.MailRecipient` sends to an address only when a profile of the account lists it
  defp unlisted_line(%{listed?: true}, _io), do: :ok
  defp unlisted_line(_found, io), do: io.out.("note: the user's profile does not have this address, so no mail (a new password, for example) reaches it until it does")

  defp connect_describe(:bad_user, _), do: "--user takes the id of a user; nothing was changed"
  defp connect_describe(:no_user, _), do: "no user of that organisation matches; nothing was changed"
  defp connect_describe({:several_users, n}, _), do: "#{n} users of that organisation have that address; name one with --user; nothing was changed"

  defp connect_describe({:unreadable, n}, _),
    do: "the addresses of #{n} users of that organisation could not be read, so nobody can say that only one matches; check the key store, or name the user with --user; nothing was changed"

  defp connect_describe(:erased, _), do: "that user was erased; nothing was changed"
  defp connect_describe(:has_sign_in, _), do: "that user already has a sign-in, with another address; nothing was changed"
  defp connect_describe(:not_a_member, _), do: "that user has no active membership of the organisation, so a sign-in would open nothing; nothing was changed"
  defp connect_describe(:account_of_another_user, _), do: "the account of that address belongs to another user of the organisation; nothing was changed"
  defp connect_describe(:changed, _), do: "the user or the account changed while the command ran; run it again; nothing was changed"
  defp connect_describe(:unconfirmed, form), do: describe(:unconfirmed, form)
  defp connect_describe(reason, _), do: member_describe(reason)

  defp check_address(email) do
    if Regex.match?(~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/, String.trim(email)), do: :ok, else: {:error, :bad_email}
  end

  @doc """
  `mix <app>.demo.account`. Without arguments: create the demo account, or say it exists. `--new-password`: set a
  generated password on it. `--setup`: the call `mix setup` makes; it acts in development only and says so otherwise.
  An account that holds the demo address and was not created by a server command is never touched (exit 1).
  `opts[:env_reader]` is the environment seam.
  """
  @spec demo_account([String.t()], map(), io(), keyword()) :: 0 | 1
  def demo_account(argv, mods, io, opts \\ []) do
    switches = [new_password: :boolean, setup: :boolean]
    env = env(Keyword.get(opts, :env_reader, &Mix.env/0))
    prod? = env == :prod

    case OptionParser.parse(argv, strict: switches) do
      {parsed, [], []} ->
        cond do
          parsed[:setup] && env != :dev ->
            io.out.("demo account: not created (it is created by `mix setup` in development only)")
            0

          true ->
            demo_for(AccountCreate.credential_id(@demo_email, mods), parsed, mods, io, opts, prod?)
        end

      _ ->
        refuse(io, "usage: demo.account [--new-password] [--setup]")
    end
  end

  defp demo_for(nil, parsed, mods, io, opts, prod?) do
    if parsed[:new_password],
      do: refuse(io, "the demo account does not exist yet: run the demo account command without --new-password"),
      else: demo_create(mods, io, opts, prod?)
  end

  defp demo_for(id, parsed, mods, io, opts, prod?) do
    cond do
      not AccountCreate.server_created?(id, mods) ->
        refuse(
          io,
          "an account with the demo address exists and was not created by this command, or its creation record is gone; set a password with #{command_hint(form(opts), :account_password, "demo@example.com")}"
        )

      parsed[:new_password] ->
        password = AccountCreate.generate_password()

        case Reset.change_password(mods, id, password, detail: @by) do
          {:ok, _} ->
            io.out.("demo account: #{@demo_email} has a new password")
            io.out.("password: #{password}")
            io.out.(revoked_line())
            io.out.(open_page_line())
            prod_line(io, prod?)
            0

          {:error, reason} ->
            refuse(io, describe(reason))
        end

      true ->
        io.out.("demo account: #{@demo_email} exists. To set a new password run the demo account command with --new-password")
        0
    end
  end

  defp demo_create(mods, io, opts, prod?) do
    password = AccountCreate.generate_password()
    {first, last} = split_name(@demo_name)
    attrs = %{email: @demo_email, password: password, org_name: @demo_org, first_name: first, last_name: last}

    case AccountCreate.create(attrs, mods) do
      {:ok, _rows} ->
        announce(io, @demo_email, password, true, Keyword.get(opts, :signin_path, "/login"))
        prod_line(io, prod?)
        0

      {:error, reason} ->
        refuse(io, describe(reason))
    end
  end

  defp create(email, parsed, mods, io, opts) do
    with {:ok, password, generated?} <- password(parsed, io),
         {first, last} = split_name(parsed[:name]),
         attrs = %{
           email: email,
           password: password,
           org_name: parsed[:org] || @default_org,
           first_name: first,
           last_name: last
         },
         {:ok, _rows} <- AccountCreate.create(attrs, mods) do
      announce(io, email, password, generated?, Keyword.get(opts, :signin_path, "/login"))
      0
    else
      {:error, reason} -> refuse(io, describe(reason))
    end
  end

  defp set_password(id, email, parsed, mods, io) do
    with {:ok, password, generated?} <- password(parsed, io),
         {:ok, _} <- Reset.change_password(mods, id, password, detail: @by) do
      io.out.("password set for: #{String.trim(email)}")
      if generated?, do: io.out.("password: #{password}"), else: io.out.("password: the one read from standard input")
      io.out.(revoked_line())
      io.out.(open_page_line())
      0
    else
      {:error, reason} -> refuse(io, describe(reason))
    end
  end

  defp revoked_line, do: "every session of the account was signed out"

  defp open_page_line,
    do: "a page that is open stays connected until it next loads (this command runs apart from the server)"

  defp prod_line(io, true),
    do:
      io.out.(
        "note: this is a normal owner account; remove it or change its password before real use (--new-password)"
      )

  defp prod_line(_io, _prod?), do: :ok

  defp announce(io, email, password, generated?, signin_path) do
    io.out.("account created")
    io.out.("email: #{email}")
    if generated?, do: io.out.("password: #{password}"), else: io.out.("password: the one read from standard input")
    io.out.("sign in at: #{signin_path}")
  end

  defp password(parsed, io) do
    if parsed[:password_stdin] do
      case io.stdin.() do
        pw when is_binary(pw) ->
          pw = pw |> String.trim_trailing("\n") |> String.trim_trailing("\r")

          case PasswordPolicy.validate(pw) do
            :ok -> {:ok, pw, false}
            {:error, reason} -> {:error, reason}
          end

        _ ->
          {:error, :no_password_on_stdin}
      end
    else
      {:ok, AccountCreate.generate_password(), true}
    end
  end

  defp split_name(nil), do: {nil, nil}

  defp split_name(name) do
    case name |> String.trim() |> String.split(~r/\s+/, parts: 2) do
      [""] -> {nil, nil}
      [first] -> {first, nil}
      [first, last] -> {first, last}
    end
  end

  defp describe(:address_taken), do: "that address already has an account; nothing was changed"

  defp describe(:weak_password),
    do: "the password is too weak: use at least #{PasswordPolicy.min_length()} characters; nothing was changed"

  defp describe(:unconfirmed), do: describe(:unconfirmed, :mix)

  defp describe(:suspended_member),
    do: "that account's membership of the operator organisation is not active (suspended or invited); it was not changed"

  defp describe(:other_role),
    do: "that account is already a member of the operator organisation with a role the operator console does not accept; nothing was changed"

  defp describe(:bad_email), do: "that is not a valid email address; nothing was created"
  defp describe(:no_password_on_stdin), do: "no password was given on standard input; nothing was changed"
  defp describe(:identity_mods_missing), do: "the identity resources are not configured; nothing was changed"
  defp describe(_other), do: "the command could not finish; nothing was written"

  defp describe(:unconfirmed, form),
    do:
      "that account's address is not confirmed, so nothing was changed; set its password with #{command_hint(form, :account_password, "<email>")} (which proves the address and retires the identities bound before it) and run this again"

  defp describe(reason, _form), do: describe(reason)

  # Where a message names a next step, the form the caller runs: `:mix` (the generated mix tasks, the default) or
  # `:release` (the generated `<App>.Release` functions, called with `bin/<app> eval`; there is no Mix there).
  defp form(opts), do: Keyword.get(opts, :form, :mix)

  defp command_hint(:release, command, arg), do: "`bin/<app> eval '<App>.Release.#{command}([\"#{arg}\"])'`"
  defp command_hint(_mix, command, arg), do: "`mix <app>.#{command |> to_string() |> String.replace("_", ".")} #{arg}`"

  defp refuse(io, line) do
    io.err.("error: " <> line)
    1
  end
end
