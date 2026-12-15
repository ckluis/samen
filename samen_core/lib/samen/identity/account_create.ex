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
  and `mix <app>.demo.account` tasks). The generated release holds no account command. No controller, LiveView, API route, MCP tool or
  automation action calls it: `Samen.AccountCreateReachTest` scans those trees.

  `opts[:inject_failure_after]` and `opts[:after_precheck]` are TEST-ONLY (`:org | :credential | :user | :membership | :proof`): the transaction
  fails right after that step, so a test proves every earlier row rolled back.
  """

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.Hasher
  alias Samen.Auth.PasswordPolicy
  alias Samen.Identity.Confirm
  alias Samen.Identity.Register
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
  Create the account. `attrs`: `:email`, `:password`, `:org_name`, optional `:first_name` / `:last_name`.

  `{:ok, %{org:, user:, credential:, membership:}}`, or `{:error, reason}` with `reason` one of `:bad_email`,
  `:weak_password`, `:address_taken`, `:identity_mods_missing` or the failure that rolled the transaction back.
  """
  @spec create(map(), mods(), keyword()) :: {:ok, map()} | {:error, term()}
  def create(%{} = attrs, %{} = mods, opts \\ []) do
    email = Map.get(attrs, :email)

    with :ok <- check_email(email),
         :ok <- PasswordPolicy.validate(Map.get(attrs, :password)),
         :ok <- Confirm.require_proof_mods(mods),
         {:ok, bidx} <- BlindIndex.compute(email),
         nil <- Register.existing_credential_id(mods, bidx),
         :ok <- after_precheck(opts) do
      write(attrs, mods, bidx, Keyword.get(opts, :inject_failure_after))
    else
      id when is_binary(id) -> {:error, :address_taken}
      {:error, _} = error -> error
    end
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

  defp check_email(email) when is_binary(email),
    do: if(Regex.match?(@email, String.trim(email)), do: :ok, else: {:error, :bad_email})

  defp check_email(_), do: {:error, :bad_email}

  defp write(attrs, mods, bidx, inject) do
    {hash, scheme} = Hasher.hash(Map.fetch!(attrs, :password))
    attrs = Map.update!(attrs, :email, &String.trim/1)

    result =
      mods.repo.transaction(fn ->
        with {:ok, rows} <- Register.create_records(mods, attrs, bidx, hash, scheme, inject),
             {:ok, proof} <- Confirm.prove(mods, rows.credential.id),
             :ok <- inject_proof(inject),
             {:ok, _org} <- mark_onboarded(rows.org),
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
  defp mark_onboarded(org) do
    org
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:onboarded_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> Ash.update()
  end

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
