defmodule Samen.Web.Operator.Accounts do
  @moduledoc """
  The operator console's "New account" write and the owner invitation of an account, behind two doors that call the same
  functions: the LiveView events (`Samen.Web.Operator.AccountsLive` `save_new`, `Samen.Web.Operator.AccountDetailLive`
  `invite_owner`) and the form POSTs (`Samen.Web.Operator.AccountController`). `open/4` owns the role check, the plan check,
  the mail check, the create and the invitation; `invite_owner_to/5` owns the invitation of an account that exists.

  ## What a new account is

  An `Identity.Org` filed under the operator's organisation (`:open_account`: operator write role, a plan the host
  offers, a free slug; the `identity.auth.account_opened` audit row is written in the transaction that writes the org, with
  the signed-in operator person as actor), and, when an owner address is given, an invitation to be its OWNER. Everything
  that can refuse the request before a row exists (the shape of the values, the role, the operator person, the plan, the
  mail posture, the address, the inviter's limit) is checked first, so a refusal creates nothing.

  ## The owner invitation: inviter of record, role, limits

    * The inviter of record is the signed-in OPERATOR person (the audit rows' `actor_id`). The new account has no member
      yet, so there is no tenant actor to invite as.
    * The owner role is granted by operator authority, through the `Invitation` action `:create_for_account`
      (`Samen.Identity.Invite.create_for_account/4`). `ManageRole` is not applied: no actor out-ranks an owner. The write
      is refused unless the console vouched for the operator write role and the account is filed under the operator and
      has no membership of any status (`Samen.Policy.OperatorAccountTarget`).
    * Everything after the row is the merged invitation flow: the address is proved by whoever holds the mailed link
      (nothing is shown to the operator), the row is `pending` only after an answered send. A send that fails leaves the
      account created, says the invitation was not sent, and names "Invite an owner" on the account's page
      (`invite_owner_to/5`, which replaces the account's earlier live invitation); where no mail is sent it names `member.add`.
    * Limits: the merged per-inviter limit (`invite_inviter`, 20 sends an hour) applies to the operator person, and the
      per-organisation limit (`invite_org`, 50 an hour) to the invited account. A deployment that sends no mail
      (`Samen.Delivery.MailDeclaredNone`) takes no owner address: the form says so and names the server command.
  """
  use Gettext, backend: Samen.Web.Gettext

  require Ash.Query

  alias Samen.Web.Mount
  alias Samen.Web.Onboarding
  alias Samen.Web.Operator
  alias Samen.Web.Operator.Authz
  alias Samen.Web.RateLimit
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Invitations

  @type invite :: :none | :sent | {:not_sent, term()}
  @type error ::
          :forbidden
          | :no_operator
          | :invalid_input
          | :invalid_plan
          | :invalid_owner
          | :no_mail
          | :rate_limited
          | :invalid
          | :unavailable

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
  The signed-in operator PERSON of a session (the id the audit rows name), or `nil`: both doors ask this one function.
  There is no stand-in: a request with no operator person on record is refused by `open/4` and `invite_owner_to/5`.
  """
  @spec operator_id(Mount.t(), map()) :: String.t() | nil
  def operator_id(%Mount{} = mount, session) when is_map(session) do
    case Authz.principal_id(mount, session) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  @doc """
  Open the account for a form (`params`: `"name"`, optional `"plan"`, `"slug"`, `"owner_email"`), as the operator person
  `operator_id` holding `role`. `{:ok, org, invite}` (see `t:invite/0`) or `{:error, t:error/0}`; nothing is written for
  an error other than `:unavailable`/`:invalid`/`:forbidden` raised by the write itself.
  """
  @spec open(Mount.t(), term(), String.t() | nil, term()) :: {:ok, term(), invite()} | {:error, error()}
  def open(%Mount{} = mount, role, operator_id, params) do
    with {:ok, params, owner} <- shape(params),
         :ok <- check_role(role),
         :ok <- check_operator(operator_id),
         {:ok, params} <- check_plan(params, mount),
         :ok <- check_owner(owner, operator_id),
         {:ok, org} <- create(mount, role, operator_id, params) do
      {:ok, org, invite_owner(mount, operator_id, org, owner)}
    end
  end

  # The posted values are text: a nested value (`form[owner_email][x]=1`) is an invalid request, never a crash.
  defp shape(%{} = params) do
    texts = for k <- ["name", "plan", "slug", "owner_email"], do: Map.get(params, k)

    if Enum.all?(texts, &(is_nil(&1) or is_binary(&1))),
      do: {:ok, Map.take(params, ["name", "plan", "slug"]), owner_text(Map.get(params, "owner_email"))},
      else: {:error, :invalid_input}
  end

  defp shape(_params), do: {:error, :invalid_input}

  defp owner_text(value) when is_binary(value), do: String.trim(value)
  defp owner_text(_value), do: ""

  @doc "`:ok` for an operator write role, else `{:error, :forbidden}`."
  @spec check_role(term()) :: :ok | {:error, :forbidden}
  def check_role(role), do: if(Authz.write_role?(role), do: :ok, else: {:error, :forbidden})

  defp check_operator(id), do: if(is_binary(id) and id != "", do: :ok, else: {:error, :no_operator})

  # A blank address is no owner. An address is a plausible one and the deployment sends mail, and the operator person is
  # under the inviter limit (peeked: the invitation counts it when it is sent). The invited account is new, so the
  # per-account limit cannot be reached.
  defp check_owner("", _operator_id), do: :ok

  defp check_owner(address, operator_id) do
    cond do
      not plausible_address?(address) -> {:error, :invalid_owner}
      Samen.Delivery.MailDeclaredNone.declared?() -> {:error, :no_mail}
      true -> check_inviter_limit(operator_id)
    end
  end

  defp plausible_address?(address), do: byte_size(address) <= 254 and Regex.match?(~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/, address)

  defp check_inviter_limit(operator_id),
    do: if(RateLimit.over_limit?(:invite_inviter, :user_id, to_string(operator_id)), do: {:error, :rate_limited}, else: :ok)

  defp create(mount, role, operator_id, params) do
    scope = Operator.scope(mount)
    attrs = Map.put(params, "org_id", Operator.org_id(mount))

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
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      {:error, _invalid} -> {:error, :invalid}
    end
  end

  @doc """
  Invite `owner_email` as the owner of `org` (an account just opened by the operator `operator_id`). `:none` for a blank
  address; `:sent`, or `{:not_sent, cause}` (a `Samen.Web.Settings.Invitations.cause_message/1` cause, `:rate_limited`,
  or `:unavailable`/`:forbidden`): the account stays, and the operator is told the invitation was not sent.
  """
  @spec invite_owner(Mount.t(), String.t() | nil, term(), String.t()) :: invite()
  def invite_owner(_mount, _operator_id, _org, ""), do: :none

  def invite_owner(%Mount{} = mount, operator_id, org, owner_email) when is_binary(owner_email) do
    # The operator organisation's own scope (the console's), naming the signed-in operator person as the actor of record.
    operator_scope = Operator.scope(mount)
    scope = %{operator_scope | actor: Map.put(operator_scope.actor, :id, operator_id)}

    with :ok <- rate_limit(operator_id, org.id),
         {:ok, _invitation, _raw_token} <-
           Guard.write(:operator_account_owner_invite, scope, fn ->
             Samen.Identity.Invite.create_for_account(Invitations.mods(mount), scope, org.id, owner_email)
           end) do
      :sent
    else
      {:error, %Ash.Error.Forbidden{}} -> {:not_sent, :forbidden}
      {:error, reason} -> {:not_sent, reason}
    end
  end

  # What an operator-sent invitation counts against: the operator person (`invite_inviter`) and the invited account
  # (`invite_org`), the two merged limits. The keys are ids, never an address.
  defp rate_limit(operator_id, org_id) do
    with :ok <- RateLimit.check(:invite_inviter, :user_id, to_string(operator_id)) do
      RateLimit.check(:invite_org, :org_id, to_string(org_id))
    end
  end

  @doc """
  "Invite an owner" for an account that exists (the account's page): the same invitation `open/4` sends, for the account
  `org_id` filed under the operator and joined by nobody. It replaces the account's earlier live invitation. `{:ok,
  :sent}`, or `{:error, error}` with `:forbidden` (no write role, or an account that has a member or is not the operator's)
  and the causes of `t:invite/0` as `{:not_sent, cause}` inside `{:ok, _}`.
  """
  @spec invite_owner_to(Mount.t(), term(), String.t() | nil, term(), term()) :: {:ok, invite()} | {:error, error()}
  def invite_owner_to(%Mount{} = mount, role, operator_id, org_id, owner_email) do
    owner = if is_binary(owner_email), do: String.trim(owner_email), else: nil

    with :ok <- check_role(role),
         :ok <- check_operator(operator_id),
         true <- is_binary(org_id) and is_binary(owner) and owner != "" or {:error, :invalid_owner},
         :ok <- check_owner(owner, operator_id),
         %{} = org <- find_account(mount, org_id) || {:error, :forbidden} do
      case invite_owner(mount, operator_id, org, owner) do
        {:not_sent, :forbidden} -> {:error, :forbidden}
        result -> {:ok, result}
      end
    end
  end

  # The account `org_id` of the operator's book, or `nil`.
  defp find_account(mount, org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, id} ->
        operator_org = Operator.org_id(mount)

        Mount.resource(mount, Org)
        |> Ash.Query.filter(id == ^id and org_id == ^operator_org)
        |> Ash.Query.ensure_selected([:name, :org_id])
        |> Ash.Query.limit(1)
        |> Ash.read!(authorize?: false)
        |> List.first()

      :error ->
        nil
    end
  end

  @doc "Whether the account `org_id` has no membership of any status (the account page offers \"Invite an owner\" then)."
  @spec without_members?(Mount.t(), String.t()) :: boolean()
  def without_members?(%Mount{} = mount, org_id) when is_binary(org_id) do
    Mount.resource(mount, Membership)
    |> Ash.Query.filter(org_id == ^org_id)
    |> Ash.Query.ensure_selected([:id])
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> Kernel.==([])
  end

  @running [:active, :trialing, :past_due, :unpaid]

  @doc false
  # Whether the subscription (`%{status: _}` or `nil`) of the account `org_id` runs on while nobody is a member any more: everybody left or was removed.
  @spec deserted?(Mount.t(), String.t(), map() | nil) :: boolean()
  def deserted?(%Mount{} = mount, org_id, %{status: status}) when status in @running do
    removed = Samen.Identity.Members.removed()

    not (Mount.resource(mount, Membership)
         |> Ash.Query.filter(org_id == ^org_id and (is_nil(status) or status != ^removed))
         # authz-scope: whether an account of the operator's own book has a member; the answer is yes or no
         |> Ash.exists?(authorize?: false))
  end

  def deserted?(_mount, _org_id, _subscription), do: false

  @doc """
  The one message both doors show for the result of `open/4` or `invite_owner_to/5`: `{:info | :error, text}`. The text
  of a refusal names what to do next; a failed owner invitation names "Invite an owner" on the account's page, or
  `member.add` where no mail is sent.
  """
  @spec message({:ok, term(), invite()} | {:ok, invite()} | {:error, error()}) :: {:info | :error, String.t()}
  def message({:ok, org, invite}), do: created_message(org, invite)
  def message({:ok, :sent}), do: {:info, gettext("The owner was invited by mail.")}
  def message({:ok, {:not_sent, reason}}), do: {:error, not_sent_message(reason)}
  def message({:error, :forbidden}), do: {:error, gettext("You don't have permission to open accounts or invite their owners.")}
  def message({:error, :no_operator}), do: {:error, gettext("No operator person is signed in, so nothing was written.")}
  def message({:error, :invalid_input}), do: {:error, gettext("That request was not understood. Nothing was written.")}
  def message({:error, :invalid_plan}), do: {:error, gettext("That plan is not offered. Pick one of the configured plans, or leave it blank.")}
  def message({:error, :invalid_owner}), do: {:error, gettext("That owner email is not an address. Nothing was written.")}

  def message({:error, :no_mail}),
    do: {:error, gettext("%{notice} The owner is added with the server command %{server_command}. Nothing was written.", notice: Samen.Delivery.MailDeclaredNone.notice(), server_command: server_command())}

  def message({:error, :rate_limited}), do: {:error, gettext("Too many invitations were sent just now. Nothing was written; try again later.")}
  def message({:error, :invalid}), do: {:error, gettext("That account could not be saved: check the name and the slug.")}
  def message({:error, :unavailable}), do: {:error, Guard.write_copy(:unavailable, gettext("save that account"))}

  defp created_message(org, :none), do: {:info, gettext("Account %{name} created.", name: org.name)}
  defp created_message(org, :sent), do: {:info, gettext("Account %{name} created. The owner was invited by mail.", name: org.name)}
  defp created_message(org, {:not_sent, reason}), do: {:error, gettext("Account %{name} created.", name: org.name) <> " " <> not_sent_message(reason)}

  defp not_sent_message(reason) do
    next =
      if Samen.Delivery.MailDeclaredNone.declared?(),
        do: gettext("Add the owner with the server command %{server_command}.", server_command: server_command()),
        else: gettext("Open the account and choose \"Invite an owner\" to send it.")

    gettext("The owner invitation was not sent.") <> " " <> (Invitations.cause_message(reason) || gettext("Nothing was sent.")) <> " " <> next
  end
end
