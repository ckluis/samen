defmodule Samen.Identity.AccountCommand do
  @moduledoc """
  The two server commands that make an account without mail, as one function each over `Samen.Identity.AccountCreate`:

    * `account_create/3` — `<email> [--name N] [--org ORG_NAME] [--password-stdin]`;
    * `demo_account/3` — the fixed demo identity (`demo@example.com`, "Demo Owner", "Demo Company") with a generated
      password, `--new-password` to set a new one, `--setup` for the automatic call of `mix setup`.

  The generated app's mix tasks and its release function parse nothing themselves: they call these with the app's
  identity mods and an `io` map (`:stdin`, a zero-arity function returning the password read from standard input, and
  `:out` / `:err`, one-line writers) and exit with the returned code. A password is never taken from an argument
  (arguments show in the process list), and neither a password hash nor a token is printed or logged. A generated
  password is printed once, in the single line that starts with `password:`.
  """

  alias Samen.Auth.PasswordPolicy
  alias Samen.Identity.AccountCreate
  alias Samen.Identity.Reset
  alias Samen.Kms

  @demo_email "demo@example.com"
  @demo_name "Demo Owner"
  @demo_org "Demo Company"
  @default_org "My Organisation"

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
        do: {key, Module.concat(namespace, name)}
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
  `mix <app>.demo.account`. Without arguments: create the demo account, or say it exists. `--new-password`: set a
  generated password on it. `--setup`: the call `mix setup` makes: it acts in development only and says so otherwise.
  `opts[:prod?]` (default `Samen.Kms.prod?/0`) is a test seam.
  """
  @spec demo_account([String.t()], map(), io(), keyword()) :: 0 | 1
  def demo_account(argv, mods, io, opts \\ []) do
    switches = [new_password: :boolean, setup: :boolean]
    prod? = Keyword.get_lazy(opts, :prod?, &Kms.prod?/0)
    dev? = Keyword.get_lazy(opts, :dev?, &dev?/0)

    case OptionParser.parse(argv, strict: switches) do
      {parsed, [], []} ->
        cond do
          parsed[:setup] && not dev? ->
            io.out.("demo account: not created (it is created by `mix setup` in development only)")
            0

          parsed[:new_password] ->
            new_password(mods, io, prod?)

          true ->
            demo(mods, io, opts, prod?)
        end

      _ ->
        refuse(io, "usage: demo.account [--new-password]")
    end
  end

  defp dev? do
    Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :dev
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

  defp demo(mods, io, opts, prod?) do
    if AccountCreate.credential_id(@demo_email, mods) do
      io.out.("demo account: #{@demo_email} exists. To set a new password run the demo account command with --new-password")
      0
    else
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
  end

  defp new_password(mods, io, prod?) do
    case AccountCreate.credential_id(@demo_email, mods) do
      nil ->
        refuse(io, "the demo account does not exist yet: run the demo account command without --new-password")

      id ->
        password = AccountCreate.generate_password()

        case Reset.change_password(mods, id, password) do
          {:ok, _} ->
            io.out.("demo account: #{@demo_email} has a new password; every session of it was signed out")
            io.out.("password: #{password}")
            prod_line(io, prod?)
            0

          {:error, reason} ->
            refuse(io, describe(reason))
        end
    end
  end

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
          pw = String.trim_trailing(pw, "\n") |> String.trim_trailing("\r")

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
    do: "the password is too weak: use at least #{PasswordPolicy.min_length()} characters; nothing was created"

  defp describe(:bad_email), do: "that is not a valid email address; nothing was created"
  defp describe(:no_password_on_stdin), do: "no password was given on standard input; nothing was created"
  defp describe(:identity_mods_missing), do: "the identity resources are not configured; nothing was created"
  defp describe(_other), do: "the account could not be created; nothing was written"

  defp refuse(io, line) do
    io.err.("error: " <> line)
    1
  end
end
