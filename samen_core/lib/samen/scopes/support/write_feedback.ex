defmodule Samen.Scopes.Support.WriteFeedback do
  @moduledoc false
  # `Support.Feedback :create`: who wrote it comes from the actor and never from the input, `surface` keeps only the path of an address, the text
  # has 1 to 4000 characters (and at most 16,000 bytes), and one person or key writes at most 20 in an hour. All of them hold for the page and for the API.
  use Ash.Resource.Change

  require Ash.Query

  @max 4000
  @an_hour 20

  @doc "The most characters of a text."
  def max_length, do: @max

  @impl true
  def change(changeset, _opts, %{actor: actor}) do
    case author(actor) do
      {:ok, id} ->
        changeset
        |> Ash.Changeset.force_change_attributes(%{author_id: id, source: if(is_map(actor[:api_key]), do: :agent, else: :person), surface: surface(input(changeset, :surface)), status: :new})
        |> check_text(input(changeset, :body))
        |> Ash.Changeset.before_action(&within_limit(&1, id))

      # a request without a valid key: refused like any other route refuses it, whatever its body says
      :error when is_nil(actor) ->
        Ash.Changeset.add_error(changeset, Ash.Error.Forbidden.Policy.exception([]))

      :error ->
        # text: the answer of the API; the page has a sentence of its own
        Ash.Changeset.add_error(changeset, field: :author_id, message: "feedback is written by a person or a key of the organization")
    end
  end

  defp author(%{id: id}) when is_binary(id), do: Ecto.UUID.cast(id)
  defp author(_nobody), do: :error

  defp input(changeset, name), do: Map.get(changeset.params, name) || Map.get(changeset.params, to_string(name))

  defp check_text(changeset, text) when is_binary(text) do
    if String.trim(text) != "" and byte_size(text) <= 4 * @max and String.length(text) <= @max, do: changeset, else: no_text(changeset)
  end

  defp check_text(changeset, _none), do: no_text(changeset)
  # text: the answer of the API; the page has a sentence of its own
  defp no_text(changeset), do: Ash.Changeset.add_error(changeset, field: :body, message: "must have 1 to #{@max} characters")

  # The route of an address: without its host, query and fragment, and with an ellipsis for a part that is no name. The operator reads what is kept.
  defp surface(text) when is_binary(text) do
    case URI.new(String.trim(text)) do
      {:ok, %URI{path: path}} when is_binary(path) and path != "" -> path |> short() |> route()
      _none -> nil
    end
  end

  defp surface(_none), do: nil
  defp short(path), do: if(byte_size(path) <= 4 * 200, do: path)

  defp route(nil), do: nil
  defp route(path), do: path |> String.split("/") |> Enum.map_join("/", &if(name?(&1), do: &1, else: "…")) |> String.slice(0, 200)

  # A name of a page or a tool: words of letters with a short number at the end, such as `sales-pipeline_2026`. What else stands in a path belongs to
  # somebody: an address, the token of a link, the id of a row, a telephone number.
  defp name?(part), do: part |> String.split(["-", "_", ".", ":"]) |> Enum.all?(&(&1 =~ ~r/\A[A-Za-z]{0,23}\d{0,6}\z/))

  defp within_limit(changeset, author) do
    since = DateTime.add(DateTime.utc_now(), -3600)
    org_id = Ash.Changeset.get_attribute(changeset, :org_id)

    # one at a time for a writer, in the transaction that writes: two at once would both count without the other
    AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate).query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["samen.feedback:#{org_id}:#{author}"])

    written =
      changeset.resource
      |> Ash.Query.filter(org_id == ^org_id and author_id == ^author and inserted_at > ^since)
      # authz-scope: how many the writer wrote in the organization in the last hour
      |> Ash.count!(authorize?: false)

    # text: the answer of the API; the page has a sentence of its own
    if written < @an_hour, do: changeset, else: Ash.Changeset.add_error(changeset, field: :author_id, message: "too many in one hour")
  end
end
