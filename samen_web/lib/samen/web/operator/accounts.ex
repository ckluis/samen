defmodule Samen.Web.Operator.Accounts do
  @moduledoc """
  The operator console's "New account" write, shared by its two doors: the LiveView event
  (`Samen.Web.Operator.AccountsLive` `save_new`) and the no-JavaScript form POST
  (`Samen.Web.Operator.AccountController`). One module owns what is checked and what is written.

  ## What a new account is

  An `Identity.Org` filed under the operator's organisation (`:open_account`: operator write role, a plan the host
  offers, a free slug; the `identity.account_opened` audit row is written in the transaction that writes the org, with
  the signed-in operator as actor), and, when an owner address is given, an invitation to be its OWNER.

  ## The owner invitation: inviter of record, role, limits

    * The inviter of record is the signed-in OPERATOR person (the audit rows' `actor_id`). The new account has no member
      yet, so there is no tenant actor to invite as.
    * The owner role is granted by operator authority, through the `Invitation` action `:create_for_account`
      (`Samen.Identity.Invite.create_for_account/4`). `ManageRole` is not applied: no actor out-ranks an owner. The write
      is refused unless the console vouched for the operator write role and the account is filed under the operator and
      has no active member (`Samen.Policy.OperatorAccountTarget`).
    * Everything after the row is the merged invitation flow: the address is proved by whoever holds the mailed link
      (nothing is shown to the operator), the row is `pending` only after an answered send, and a failed send leaves the
      account created and says the invitation was not sent.
    * Limits: the merged per-inviter limit (`invite_inviter`, 20 sends an hour) applies to the operator person, and the
      per-organisation limit (`invite_org`, 50 an hour) to the invited account. A deployment that sends no mail
      (`Samen.Delivery.MailDeclaredNone`) takes no owner address: the form says so and names the server command.
  """

  alias Samen.Web.Mount
  alias Samen.Web.Onboarding
  alias Samen.Web.Operator
  alias Samen.Web.Operator.Authz
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Invitations

  @doc "The server command that adds a person where no mail is sent."
  @spec server_command() :: String.t()
  def server_command, do: "member.add"

  @doc """
  The plan a form names, checked against the plans the host offers (`Samen.Web.Onboarding.plan_choices/2`): blank is
  the column default (the key is dropped), an offered plan stays, anything else (or a host that offers none) is refused.
  """
  @spec check_plan(map(), Mount.t()) :: {:ok, map()} | {:error, :invalid_plan}
  def check_plan(params, %Mount{} = mount) do
    case params |> Map.get("plan") |> to_string() |> String.trim() do
      "" ->
        {:ok, Map.delete(params, "plan")}

      plan ->
        case Onboarding.plan_choices(mount, Operator.org_id(mount)) do
          {:ok, choices} -> if Enum.any?(choices, &(&1.key == plan)), do: {:ok, Map.put(params, "plan", plan)}, else: {:error, :invalid_plan}
          :not_configured -> {:error, :invalid_plan}
        end
    end
  end

  @doc """
  The id the audit rows name as the operator: the signed-in person of the session, else (a host with no framework
  sign-in: development) the operator organisation's id.
  """
  @spec operator_id(Mount.t(), map()) :: String.t() | nil
  def operator_id(%Mount{} = mount, session) when is_map(session) do
    case Authz.principal_id(mount, session) do
      id when is_binary(id) -> id
      _ -> Operator.org_id(mount)
    end
  end

  @doc """
  Open the account for a POSTed form (`params`: `"name"`, optional `"plan"`, `"slug"`, `"owner_email"`), as the operator
  `operator_id` holding `role`. `{:ok, org, invite}` where `invite` is `:none` (no owner address), `:sent`, or
  `{:not_sent, cause}`; `{:error, :forbidden | :invalid_plan | :no_mail | :invalid | :unavailable}`.
  """
  @spec open(Mount.t(), term(), String.t() | nil, map()) :: {:ok, term(), :none | :sent | {:not_sent, term()}} | {:error, atom()}
  def open(%Mount{} = mount, role, operator_id, params) when is_map(params) do
    owner = params |> Map.get("owner_email") |> to_string() |> String.trim()

    with :ok <- check_role(role),
         {:ok, params} <- check_plan(params, mount),
         :ok <- check_mail(owner),
         {:ok, org} <- create(mount, role, operator_id, params) do
      {:ok, org, invite_owner(mount, operator_id, org, owner)}
    end
  end

  @doc "`:ok` for an operator write role, else `{:error, :forbidden}`."
  @spec check_role(term()) :: :ok | {:error, :forbidden}
  def check_role(role), do: if(Authz.write_role?(role), do: :ok, else: {:error, :forbidden})

  defp check_mail(""), do: :ok
  defp check_mail(_owner), do: if(Samen.Delivery.MailDeclaredNone.declared?(), do: {:error, :no_mail}, else: :ok)

  defp create(mount, role, operator_id, params) do
    scope = Operator.scope(mount)
    attrs = params |> Map.take(["name", "plan", "slug"]) |> Map.put("org_id", Operator.org_id(mount))

    result =
      Guard.write(:operator_open_account, scope, fn ->
        Mount.resource(mount, Org)
        |> Ash.Changeset.for_create(:open_account, attrs,
          scope: scope,
          context: %{samen_operator_write: Authz.write_role?(role), samen_operator_id: operator_id}
        )
        |> Ash.create(scope: scope)
      end)

    case result do
      {:ok, org} -> {:ok, org}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, _invalid} -> {:error, :invalid}
    end
  end

  @doc """
  Invite `owner_email` as the owner of `org` (an account just opened by the operator `operator_id`). `:none` for a blank
  address; `:sent`, or `{:not_sent, cause}` (a `Samen.Web.Settings.Invitations.cause_message/1` cause, or `:unavailable`/
  `:refused`): the account stays, and the operator is told the invitation was not sent.
  """
  @spec invite_owner(Mount.t(), String.t() | nil, term(), String.t()) :: :none | :sent | {:not_sent, term()}
  def invite_owner(_mount, _operator_id, _org, ""), do: :none

  def invite_owner(%Mount{} = mount, operator_id, org, owner_email) when is_binary(owner_email) do
    # The operator organisation's own scope (the console's), naming the signed-in operator as the actor of record.
    operator_scope = Operator.scope(mount)
    scope = %{operator_scope | actor: Map.put(operator_scope.actor, :id, operator_id)}

    mods = Map.put(Invitations.mods(mount), :org, Mount.resource(mount, Org))

    with :ok <- rate_limit(operator_id, org.id),
         {:ok, _invitation, _raw_token} <-
           Guard.write(:operator_account_owner_invite, scope, fn -> Samen.Identity.Invite.create_for_account(mods, scope, org.id, owner_email) end) do
      :sent
    else
      {:error, reason} -> {:not_sent, reason}
    end
  end

  # What an operator-sent invitation counts against: the operator person (`invite_inviter`) and the invited account
  # (`invite_org`), the two merged limits. The keys are ids, never an address.
  defp rate_limit(operator_id, org_id) do
    with :ok <- Samen.Web.RateLimit.check(:invite_inviter, :user_id, to_string(operator_id)) do
      Samen.Web.RateLimit.check(:invite_org, :org_id, to_string(org_id))
    end
  end

  @doc "The sentence an operator reads for the result of `open/4`'s invitation (`nil` when there is nothing to add)."
  @spec invite_notice(:none | :sent | {:not_sent, term()}) :: String.t() | nil
  def invite_notice(:none), do: nil
  def invite_notice(:sent), do: "The owner was invited by mail."

  def invite_notice({:not_sent, reason}),
    do: "The account was created, but the owner invitation was not sent. " <> (Invitations.cause_message(reason) || "Nothing was sent.")
end
