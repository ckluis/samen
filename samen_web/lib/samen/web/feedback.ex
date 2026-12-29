defmodule Samen.Web.Feedback do
  @moduledoc """
  What people say about the app (`Samen.Scopes.Support.Feedback`): the organization's page `<settings>/feedback` and the operator's `/operator/feedback`.

  An app that lists the suite Support has both, also while the suite is off. A member writes and reads their own; an owner or admin reads all of the
  organization's. The operator reads those of every organization in their scope with the text masked, unless a grant opens it, and sets the status.
  """

  use Gettext, backend: Samen.Web.Gettext

  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Scope.Role
  alias Samen.Scopes.Support.Feedback
  alias Samen.Web.{Mount, Operator}
  alias Samen.Web.Operator.{Authz, Impersonation, RecordReveal}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Reads

  @shown 100
  @kinds ~w(wrong missing idea)
  @statuses ~w(new seen done)

  @doc "Whether the app keeps feedback: it lists the suite Support."
  @spec on?() :: boolean()
  def on?, do: Samen.Suite.Names.runs?(Samen.Scopes.Support)

  @doc "The kinds a writer chooses from."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The statuses, in the order in which they follow."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "The path of the organization's page."
  @spec path(Mount.t()) :: String.t()
  def path(mount), do: "#{Mount.label(mount, :settings_path, "/settings")}/feedback"

  @doc "The path of the operator's page."
  @spec operator_path(Mount.t()) :: String.t()
  def operator_path(mount), do: "#{Mount.label(mount, :operator_path, "/operator")}/feedback"

  # -- the organization ----------------------------------------------------------------------------------------------

  @doc "The newest feedback `scope` may read, with the text as its plane gives it."
  @spec list(Mount.t(), Samen.Scope.t()) :: {:ok, [struct()]} | {:error, :unavailable}
  def list(mount, scope) do
    Guard.run(:settings_feedback, scope, fn ->
      Feedback |> newest() |> Ash.read!(scope: scope) |> PiiResolution.resolve(Feedback, scope.actor, repo: mount.repo)
    end)
  end

  defp newest(query), do: query |> Ash.Query.ensure_selected([:org_id, :body]) |> Ash.Query.sort(inserted_at: :desc, id: :desc) |> Ash.Query.limit(@shown)

  @doc "Write `form` as the person of `party` (`Samen.Web.Settings.Reads.party/3`) in `org_id`. The answer is a code of `message/1`."
  @spec write(Mount.t(), String.t() | nil, map(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def write(mount, org_id, party, form) do
    with :ok <- if(on?(), do: :ok, else: {:error, :no_feedback}),
         {:ok, scope} <- writer(mount, org_id, party),
         {:ok, _} <- create(scope, org_id, form) do
      {:ok, "sent"}
    else
      {:error, reason} -> {:error, code(reason)}
    end
  end

  defp writer(mount, org_id, party) do
    case Reads.actor_in_org(mount, org_id, party.ref) do
      {:ok, %{id: id, role: role}} -> if Role.at_least?(role, :member), do: {:ok, Reads.user_scope(mount, org_id, id, role)}, else: {:error, :forbidden}
      {:error, :unavailable} -> {:error, :unavailable}
      _nobody -> {:error, :forbidden}
    end
  end

  defp create(scope, org_id, form) do
    Feedback
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, kind: text(form["kind"]), surface: text(form["surface"]), body: text(form["body"])}, scope: scope)
    |> Ash.create()
  end

  # -- the operator --------------------------------------------------------------------------------------------------

  @doc """
  The newest feedback of every organization in the operator's scope, of one status or of all (`nil`), with the names of the organizations. The text is
  what the operator plane gives this operator: masked, or clear where a grant opens it.
  """
  @spec all(Mount.t(), String.t() | nil, String.t() | nil) :: {:ok, [%{feedback: struct(), organization: String.t() | nil}]} | {:error, :unavailable}
  def all(mount, operator_id, status) do
    Guard.run(:operator_feedback, nil, fn ->
      # authz-scope: which organizations wrote something, for the operator plane; those outside the operator's scope go before anything else is read
      writers = Feedback |> of_status(status) |> Ash.Query.distinct(:org_id) |> Ash.Query.select([:org_id]) |> Ash.read!(authorize?: false)
      open = for %{org_id: org_id} <- writers, in_scope?(mount, operator_id, org_id), do: org_id
      # authz-scope: the operator plane reads what the organizations in the operator's scope wrote to it; the mask comes right after
      rows = Feedback |> of_status(status) |> Ash.Query.filter(org_id in ^open) |> newest() |> Ash.read!(authorize?: false)
      rows = PiiResolution.resolve(rows, Feedback, operator(operator_id), repo: mount.repo)
      names = names(mount, rows |> Enum.map(& &1.org_id) |> Enum.uniq())
      for row <- rows, do: %{feedback: row, organization: names[row.org_id]}
    end)
  end

  defp of_status(query, status) when status in @statuses, do: Ash.Query.filter(query, status == ^status)
  defp of_status(query, _all), do: Ash.Query.new(query)

  defp in_scope?(mount, operator_id, org_id), do: Impersonation.in_scope?(Operator.otp_app(mount), operator_id, org_id)
  # the operator person on their own plane, under the id a grant is for: of no organization, so without a role in one
  defp operator(operator_id), do: %{id: operator_id, org_id: nil, kind: :operator, plane: :operator, impersonation: %{session_id: nil}}

  defp names(_mount, []), do: %{}

  defp names(mount, ids) do
    mount
    |> Mount.resource(Org)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    # authz-scope: the names of the organizations whose feedback is on the page
    |> Ash.read!(authorize?: false)
    |> Map.new(&{&1.id, &1.name})
  end

  @doc "Set the status of the feedback `id`, as the operator person `operator_id` holding `role`. The answer is a code of `message/1`."
  @spec set_status(Mount.t(), term(), String.t() | nil, String.t(), term()) :: {:ok, String.t()} | {:error, String.t()}
  def set_status(mount, role, operator_id, id, status) do
    with :ok <- if(Authz.write_role?(role), do: :ok, else: {:error, :forbidden}),
         :ok <- if(is_binary(operator_id) and operator_id != "", do: :ok, else: {:error, :no_operator}),
         :ok <- if(on?(), do: :ok, else: {:error, :no_feedback}),
         :ok <- if(status in @statuses, do: :ok, else: {:error, :unknown}),
         {:ok, feedback} <- find(mount, operator_id, id),
         {:ok, _} <- write_status(mount, feedback, operator_id, status) do
      {:ok, "status_set"}
    else
      {:error, reason} -> {:error, code(reason)}
    end
  end

  # one the operator may not see is as unknown as one that is not there
  defp find(mount, operator_id, id) do
    with {:ok, id} <- Guard.cast_id(id),
         # authz-scope: the one row the operator names, kept only when its organization is in the operator's scope
         {:ok, row} <- Feedback |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one(authorize?: false) do
      if row != nil and in_scope?(mount, operator_id, row.org_id), do: {:ok, row}, else: {:error, :not_found}
    end
  end

  defp write_status(mount, feedback, operator_id, status) do
    feedback
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_context(%{samen_operator_write: true, samen_operator_id: operator_id})
    |> Ash.Changeset.for_update(:set_status, %{status: status}, scope: Operator.scope(mount))
    |> Ash.update()
  end

  @doc """
  Ask the organization of the feedback `id` to let the operator person read its text, for `reason`: `Samen.Web.Operator.RecordReveal.request/4`, so
  with an open session for the organization, and an owner or admin there decides. The answer is `:requested` or the refusal.
  """
  @spec ask(Mount.t(), term(), String.t() | nil, String.t(), term()) :: atom()
  def ask(mount, role, operator_id, id, reason) do
    with true <- on?(),
         {:ok, feedback} <- find(mount, operator_id, id),
         labels = Map.merge(mount.labels, %{records_domain: Samen.Scopes.Support, records_resource: Feedback}),
         asks = %{mount: %{mount | labels: labels}, operator_id: operator_id, operator_role: role},
         {:ok, _request} <- RecordReveal.request(asks, feedback.org_id, feedback.id, reason) do
      :requested
    else
      {:error, reason} when is_atom(reason) -> reason
      {:error, _reason} -> :unavailable
      false -> :not_found
    end
  end

  # -- words ---------------------------------------------------------------------------------------------------------

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""

  defp code(reason) when reason in [:forbidden, :no_operator, :no_feedback, :unknown, :unavailable], do: Atom.to_string(reason)
  defp code(:not_found), do: "unknown"
  defp code(%Ash.Error.Forbidden{}), do: "forbidden"

  defp code(%Ash.Error.Invalid{errors: errors}),
    do: if(Enum.any?(errors, &(Map.get(&1, :message) == "too many in one hour")), do: "too_many", else: "invalid")

  defp code(reason) do
    Guard.report(:feedback_write, nil, reason)
    "unavailable"
  end

  @doc "The sentence for a code: `{:info | :error, text}`, or `nil`."
  @spec message(String.t() | nil) :: {:info | :error, String.t()} | nil
  def message("sent"), do: {:info, gettext("Thank you. It was sent to the people who run this app.")}
  def message("status_set"), do: {:info, gettext("The status was changed.")}
  def message("too_many"), do: {:error, gettext("You sent 20 in the last hour. Wait a while and try again. Nothing was sent.")}
  def message("invalid"), do: {:error, gettext("Choose what it is and write 1 to 4000 characters. Nothing was sent.")}
  def message("forbidden"), do: {:error, gettext("You don't have permission to do this. Nothing was changed.")}
  def message("no_operator"), do: {:error, gettext("No operator person is signed in, so nothing was changed.")}
  def message("no_feedback"), do: {:error, gettext("This app keeps no feedback.")}
  def message("unknown"), do: {:error, gettext("That feedback or status does not exist. Nothing was changed.")}
  def message("unavailable"), do: {:error, gettext("That could not be done right now. Look at the list before you try again.")}

  def message("ask_" <> code) do
    # the words of the record screen, which files the same request
    case Enum.find(RecordReveal.codes(), &(to_string(&1) == code)) do
      nil -> nil
      :denied -> {:error, gettext("Open a session for this organization first: its account page leads to one.")}
      known -> RecordReveal.message(known)
    end
  end

  def message(_code), do: nil

  @doc "The words for a kind."
  @spec kind_label(atom() | String.t()) :: String.t()
  def kind_label(kind) when kind in [:wrong, "wrong"], do: gettext("Something is wrong")
  def kind_label(kind) when kind in [:missing, "missing"], do: gettext("Something is missing")
  def kind_label(kind) when kind in [:idea, "idea"], do: gettext("An idea")

  @doc "The words for a status."
  @spec status_label(atom() | String.t()) :: String.t()
  def status_label(status) when status in [:new, "new"], do: gettext("New")
  def status_label(status) when status in [:seen, "seen"], do: gettext("Seen")
  def status_label(status) when status in [:done, "done"], do: gettext("Done")

  @doc "The words for who wrote it."
  @spec source_label(atom()) :: String.t()
  def source_label(:person), do: gettext("a person")
  def source_label(:agent), do: gettext("a program with an API key")

  @doc "What the menus call the pages."
  @spec link_text() :: String.t()
  def link_text, do: gettext("Feedback")
end
