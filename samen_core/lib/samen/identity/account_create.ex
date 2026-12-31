defmodule Samen.Identity.AccountCreate do
  @moduledoc """
  An account that is ready to sign in, created by the person who runs the server (no mail, no code).

  One transaction creates the organisation, the user, the credential (the password hashed the house way,
  `Samen.Auth.Hasher`), the owner membership and the proof of the address. Every piece is the sign-up path's own:
  `Samen.Identity.Register.create_records/6` writes the rows and `Samen.Identity.Confirm.prove/3` is the ONE event that
  sets `verified_at` (so the sign-in finds no code step). The creation audit row `identity.auth.account_created` is
  written in the same transaction; the proof's own audit rows follow the commit, as for every proof.

  An address that already has an account is refused (`{:error, :address_taken}`) and nothing is written.

  This module is for server commands only (`Samen.Identity.AccountCommand`, the generated `mix <app>.account.create`
  and `mix <app>.demo.account` tasks, and the generated `<App>.Release` functions of the same names). No controller, LiveView, API route, MCP tool or
  automation action calls it: `Samen.AccountCreateReachTest` scans those trees.

  `opts[:into]` (`%{org: org, role: role}`) puts the new person into an organisation that exists, with that role, and into
  no other: no organisation is created or marked onboarded. The operator command uses it for the operator organisation
  (`ensure_org/3`, `join/4`).

  `opts[:inject_failure_after]` and `opts[:after_precheck]` are TEST-ONLY (`:org | :credential | :user | :membership | :proof`): the transaction
  fails right after that step, so a test proves every earlier row rolled back.
  """

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.Hasher
  alias Samen.Auth.PasswordPolicy
  alias Samen.Identity.Confirm
  alias Samen.Identity.Members
  alias Samen.Identity.Register
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity.Audit

  @password_bytes 18
  @email ~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/

  @type mods :: %{
          required(:org) => module(),
          required(:credential) => module(),
          required(:user) => module(),
          required(:membership) => module(),
          required(:auth_token) => module(),
          required(:user_identity) => module(),
          required(:session) => module(),
          required(:repo) => module()
        }

  @doc """
  A random password from the system's cryptographic source: #{@password_bytes} random bytes, URL-safe base64 (24
  characters, no padding: 18 is a multiple of 3, well above the password policy's floor).
  """
  @spec generate_password() :: String.t()
  def generate_password, do: :crypto.strong_rand_bytes(@password_bytes) |> Base.url_encode64()

  @doc """
  Create the account. `attrs`: `:email`, `:password`, `:org_name` (not read with `opts[:into]`), optional `:first_name` /
  `:last_name`.

  `{:ok, %{org:, user:, credential:, membership:}}`, or `{:error, reason}` with `reason` one of `:bad_email`,
  `:weak_password`, `:address_taken`, `:identity_mods_missing` or the failure that rolled the transaction back.
  """
  @spec create(map(), mods(), keyword()) :: {:ok, map()} | {:error, term()}
  def create(%{} = attrs, %{} = mods, opts \\ []) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      email = Map.get(attrs, :email)

      with :ok <- check_email(email),
           :ok <- PasswordPolicy.validate(Map.get(attrs, :password)),
           :ok <- Confirm.require_proof_mods(mods),
           {:ok, bidx} <- BlindIndex.compute(email),
           nil <- Register.existing_credential_id(mods, bidx),
           :ok <- after_precheck(opts) do
        write(attrs, mods, bidx, Keyword.get(opts, :inject_failure_after), Keyword.get(opts, :into))
      else
        id when is_binary(id) -> {:error, :address_taken}
        {:error, _} = error -> error
      end
    end)
  end

  # TEST-ONLY seam (the `Register` `:after_precheck` precedent): a zero-arity function run after the address was found
  # free and before the write, so a test can let another create for the same address commit there.
  defp after_precheck(opts) do
    case Keyword.get(opts, :after_precheck) do
      fun when is_function(fun, 0) ->
        fun.()
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Whether the account behind `credential_id` was created by a server command (its creation audit row says so). The
  demo commands act only on such an account.
  """
  @spec server_created?(String.t(), mods()) :: boolean()
  def server_created?(credential_id, mods) do
    mods.repo
    |> Samen.AuditEvent.for_subject(credential_id)
    |> Enum.any?(&(&1.detail == "identity.auth.account_created by=server_command"))
  end

  @doc "The id of the credential holding `email`, or `nil`."
  @spec credential_id(String.t(), mods()) :: String.t() | nil
  def credential_id(email, mods) do
    case BlindIndex.compute(email) do
      {:ok, bidx} -> Register.existing_credential_id(mods, bidx)
      _ -> nil
    end
  end

  @doc """
  The organisation with id `org_id`, created with `name` when it does not exist (marked onboarded, no slug). The id is
  the one the app's configuration names, so the row is made with that id (a column no input can set: it is forced here).
  `{:ok, org}` or `{:error, reason}`.
  """
  @spec ensure_org(mods(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def ensure_org(mods, org_id, name) when is_binary(org_id) and is_binary(name) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      require Ash.Query

      mods.org
      |> Ash.Query.filter(id == ^org_id)
      # authz-scope: server command, keyed on the one organisation id the configuration names (<=1 row)
      |> Ash.read_one(authorize?: false)
      |> case do
        {:ok, %{} = org} -> {:ok, org}
        {:ok, nil} -> create_org(mods, org_id, name)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp create_org(mods, org_id, name) do
    mods.org
    |> Ash.Changeset.for_create(:create, %{name: name}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:id, org_id)
    |> Ash.Changeset.force_change_attribute(:onboarded_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> Ash.create()
  end

  @doc """
  Put the person who holds `email` into the organisation `org` with `role`, keeping their password, their other
  organisations and everything else they have: `{:ok, :added}` (a user row and a membership were written, and the audit
  row `identity.auth.member_added by=server_command`), `{:ok, :already_member}` (an active membership in a role the
  operator console accepts, `Samen.Scope.Role.operator_console_roles/0`, exists; nothing was written) or
  `{:error, :no_account | :unconfirmed | :suspended_member | :other_role | reason}`. An address nobody proved (a credential
  with no `verified_at`, whether it has a password or was made by an identity provider) is refused (`:unconfirmed`):
  authority is never attached to an address nobody proved. A suspended
  membership is refused (`:suspended_member`) and not reactivated; a removed one (`Samen.Identity.Members`) is reactivated
  with `role`.

  The join is one transaction under the credential's claim lock (`Samen.Identity.Confirm.lock_claim/2`, the lock a proof and
  an accepted invitation take): what was read before the lock is judged again under it, so two joins of one credential into
  one organisation, from this function and from `Samen.Identity.Invite.accept/3` in any mix, write one membership.

  `opts[:any_role]` (default `false`) makes an active membership in any role `{:ok, :already_member}`; without it only the
  roles the operator console accepts are (the operator organisation's rule), and another role is `{:error, :other_role}`.
  """
  @spec join(String.t(), map(), atom(), mods(), keyword()) :: {:ok, :added | :already_member} | {:error, term()}
  def join(email, %{id: org_id} = org, role, mods, opts \\ []) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      case credential_id(email, mods) do
        nil -> {:error, :no_account}
        credential_id -> join_credential(String.trim(email), credential_id, org, org_id, role, mods, opts)
      end
    end)
  end

  @doc """
  `:ok` when the person who holds `email` may be put into an organisation (`{:error, :unconfirmed}` when their address needs
  confirmation, `{:error, :no_account}` when there is none): the check `join/4` makes, so a command can refuse before it
  writes anything else.
  """
  @spec check_joinable(String.t(), mods()) :: :ok | {:error, :no_account | :unconfirmed}
  def check_joinable(email, mods) do
    case credential_id(email, mods) do
      nil -> {:error, :no_account}
      id -> if unconfirmed?(id, mods), do: {:error, :unconfirmed}, else: :ok
    end
  end

  defp join_credential(email, credential_id, org, org_id, role, mods, opts) do
    case Samen.Auth.OrgActor.resolve_result(%{user: mods.user, membership: mods.membership}, credential_id, org_id) do
      {:ok, %{role: held}} ->
        if already?(held, opts), do: {:ok, :already_member}, else: {:error, :other_role}

      :error ->
        join_new(email, credential_id, org, role, mods, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp join_new(email, credential_id, org, role, mods, opts) do
    cond do
      unconfirmed?(credential_id, mods) -> {:error, :unconfirmed}
      suspended_in?(credential_id, org.id, mods) -> {:error, :suspended_member}
      true -> write_join(email, credential_id, org, role, mods, opts)
    end
  end

  defp already?(held, opts), do: Keyword.get(opts, :any_role, false) or held in Samen.Scope.Role.operator_console_roles()

  defp unconfirmed?(credential_id, mods) do
    require Ash.Query

    mods.credential
    |> Ash.Query.filter(id == ^credential_id)
    |> Ash.Query.ensure_selected([:id, :password_hash, :verified_at])
    # authz-scope: server command, keyed on the one credential id (<=1 row); only a boolean leaves this function
    |> Ash.read!(authorize?: false)
    |> Enum.any?(&is_nil(&1.verified_at))
  end

  # A membership of the person in the organisation that is neither active (those were answered before this) nor removed.
  defp suspended_in?(credential_id, org_id, mods) do
    require Ash.Query

    mods.user
    |> Ash.Query.filter(credential_id == ^credential_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:id])
    # authz-scope: server command, keyed on the credential and the one organisation (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [user] ->
        mods.membership
        |> Ash.Query.filter(user_id == ^user.id and org_id == ^org_id)
        |> Ash.Query.ensure_selected([:id, :status])
        # authz-scope: server command, the same user in the same organisation (<=1 row)
        |> Ash.read!(authorize?: false)
        |> Enum.any?(&(Members.standing(&1.status) != :removed))

      [] ->
        false
    end
  end

  # The join is one transaction under the credential's claim lock (`Confirm.lock_claim/2`, the lock a proof takes), so
  # it runs after any other join or proof of the credential, and what it found before the lock is judged again under it:
  # two joins of one credential into one organisation write exactly one membership.
  defp write_join(email, credential_id, org, role, mods, opts) do
    result =
      mods.repo.transaction(fn ->
        with {:ok, locked} <- Confirm.lock_claim(mods, credential_id) do
          case Samen.Auth.OrgActor.resolve_result(%{user: mods.user, membership: mods.membership}, credential_id, org.id) do
            {:ok, %{role: held}} ->
              if already?(held, opts), do: :already_member, else: mods.repo.rollback(:other_role)

            :error ->
              case joinable_under_lock(locked, credential_id, org.id, mods) do
                :ok -> write_rows(email, credential_id, org, role, mods)
                {:error, reason} -> mods.repo.rollback(reason)
              end

            {:error, reason} ->
              mods.repo.rollback(reason)
          end
        else
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end)

    case result do
      {:ok, answer} -> {:ok, answer}
      {:error, reason} -> {:error, reason}
    end
  end

  defp joinable_under_lock(%{verified_at: nil}, _credential_id, _org_id, _mods), do: {:error, :unconfirmed}

  defp joinable_under_lock(_locked, credential_id, org_id, mods),
    do: if(suspended_in?(credential_id, org_id, mods), do: {:error, :suspended_member}, else: :ok)

  defp write_rows(email, credential_id, org, role, mods) do
    with {:ok, user} <- user_in(mods, credential_id, org.id, email),
         {:ok, _membership} <- membership_in(mods, org.id, user.id, role),
         {:ok, _audit} <-
           Audit.auth_event(mods.repo,
             event: "auth.member_added",
             subject_id: credential_id,
             actor_id: credential_id,
             correlation_id: org.id,
             detail: "by=server_command"
           ) do
      :added
    else
      {:error, reason} -> mods.repo.rollback(reason)
    end
  end

  # The person's user row in `org_id`, written when there is none (a credential holds one user per organisation).
  defp user_in(mods, credential_id, org_id, email) do
    require Ash.Query

    existing =
      mods.user
      |> Ash.Query.filter(credential_id == ^credential_id and org_id == ^org_id)
      |> Ash.Query.ensure_selected([:id, :org_id])
      |> Ash.Query.limit(1)
      # authz-scope: server command, keyed on the credential and the one organisation it is added to (<=1 row)
      |> Ash.read!(authorize?: false)

    case existing do
      [user] ->
        {:ok, user}

      [] ->
        mods.user
        |> Ash.Changeset.for_create(:create, %{org_id: org_id, emails: [%{label: "primary", address: email}]}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
        |> Ash.create()
    end
  end

  # The person's membership: a removed one is reactivated with `role`, otherwise one is written.
  defp membership_in(mods, org_id, user_id, role) do
    require Ash.Query

    mods.membership
    |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id and status == "removed")
    |> Ash.Query.ensure_selected([:id, :role, :status, :org_id, :user_id])
    |> Ash.Query.limit(1)
    # authz-scope: server command, the same user in the same organisation (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [removed] ->
        Members.reactivate(removed, role)

      [] ->
        mods.membership
        |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user_id, role: role}, authorize?: false)
        |> Ash.create()
    end
  end

  defp check_email(email) when is_binary(email),
    do: if(Regex.match?(@email, String.trim(email)), do: :ok, else: {:error, :bad_email})

  defp check_email(_), do: {:error, :bad_email}

  defp write(attrs, mods, bidx, inject, into) do
    {hash, scheme} = Hasher.hash(Map.fetch!(attrs, :password))
    attrs = Map.update!(attrs, :email, &String.trim/1)

    result =
      mods.repo.transaction(fn ->
        with {:ok, rows} <- Register.create_records(mods, attrs, bidx, hash, scheme, inject, into),
             {:ok, proof} <- Confirm.prove(mods, rows.credential.id),
             :ok <- inject_proof(inject),
             {:ok, _org} <- mark_onboarded(rows.org, into),
             {:ok, _audit} <- audit(mods, rows) do
          {rows, proof}
        else
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end)

    case result do
      {:ok, {rows, proof}} ->
        Confirm.finish_proof(mods, rows.credential.id, proof, [])
        {:ok, rows}

      {:error, reason} ->
        if Register.address_taken?(reason), do: {:error, :address_taken}, else: {:error, reason}
    end
  end

  # An account a person made on the server is ready to use: it does not meet the first-run wizard.
  defp mark_onboarded(org, nil) do
    org
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:onboarded_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> Ash.update()
  end

  defp mark_onboarded(org, %{org: _}), do: {:ok, org}

  defp inject_proof(:proof), do: {:error, :injected_test_failure}
  defp inject_proof(_), do: :ok

  defp audit(mods, rows) do
    Audit.auth_event(mods.repo,
      event: "auth.account_created",
      subject_id: rows.credential.id,
      actor_id: rows.credential.id,
      correlation_id: rows.org.id,
      detail: "by=server_command"
    )
  end
end
