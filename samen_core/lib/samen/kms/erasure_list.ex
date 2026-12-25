defmodule Samen.Kms.ErasureList do
  @moduledoc false
  # The erasures a database holds on record, read from that database or from a file, for `Samen.Kms.AfterRestore`.
  #
  # An entry says that a subject was erased and when: `subject_id`, `outcome` (of the latest completed report in
  # `era_erasure_report`, or `pending` for an erasure that was started and has not completed), `recorded_at` and the
  # `attestation_id` of the destroyed key, when there was one. A key that the managed key store destroyed in that database, while the
  # erasure has no completed report there, is an entry too: a restore brings that key back. No name, address or other field value is in it.
  #
  # ## The file
  #
  # Text, one line per entry with tab-separated fields, between a first and a last line:
  #
  #     samen-erasures\t1\t<identity of the key store, or ->
  #     <subject_id>\t<outcome>\t<recorded_at, ISO 8601>\t<attestation_id, or ->
  #     end\t<number of entries>\t<digest of the subject ids>
  #
  # A file that ends early, holds a line of another form, or whose number or digest does not match its lines is refused whole: a
  # shortened list would read as "these people were never erased". `write/2` never overwrites a file and creates it readable
  # by its owner only.

  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure.Report
  alias Samen.Kms
  alias Samen.Kms.SubjectKeyRow

  # the outcomes of a completed erasure (`Samen.Erasure`), and the resume marker of one that has not completed
  @completed ["shredded", "already_shredded", "absent", "key_lost"]
  @pending "pending"
  @header "samen-erasures"
  @version "1"

  @type entry :: %{subject_id: String.t(), outcome: String.t(), recorded_at: DateTime.t(), attestation_id: String.t() | nil}
  @type source :: %{store_id: String.t() | nil, entries: [entry()]}

  @doc "Every erasure on record in `repo`, the latest completed one of each subject and every one started and not completed, with the key store the database is bound to."
  @spec read_database(Ecto.Repo.t()) :: {:ok, source()} | {:error, :no_erasure_table}
  def read_database(repo) do
    if table?(repo, "era_erasure_report"),
      do: {:ok, %{store_id: store_id(repo), entries: entries(repo)}},
      else: {:error, :no_erasure_table}
  end

  defp table?(repo, name), do: match?(%{rows: [[true]]}, repo.query!("SELECT to_regclass($1) IS NOT NULL", [name]))

  @doc "The key store `repo` is bound to (`Samen.Kms.Binding`), or `nil`."
  @spec store_id(Ecto.Repo.t()) :: String.t() | nil
  def store_id(repo) do
    if table?(repo, "kms_store_binding") do
      case repo.query!("SELECT store_id FROM kms_store_binding WHERE id = 1").rows do
        [[id]] -> id
        [] -> nil
      end
    end
  end

  # A completed erasure deletes its marker, so a marker beside a completed report is a later attempt: both are entries.
  defp entries(repo) do
    completed = latest(repo, @completed)
    completed ++ tombstones(repo, MapSet.new(completed, & &1.subject_id)) ++ latest(repo, [@pending])
  end

  defp tombstones(repo, reported) do
    if table?(repo, "kms_subject_key") do
      query =
        from(k in SubjectKeyRow,
          where: k.state == "shredded",
          order_by: k.subject_id,
          select: %{subject_id: k.subject_id, outcome: "shredded", recorded_at: k.destroyed_at, attestation_id: k.attestation_id}
        )

      Enum.reject(repo.all(query), &MapSet.member?(reported, &1.subject_id))
    else
      []
    end
  end

  defp latest(repo, outcomes) do
    repo.all(
      from(r in Report,
        where: r.outcome in ^outcomes,
        distinct: r.subject_id,
        order_by: [asc: r.subject_id, desc: r.recorded_at],
        select: %{subject_id: r.subject_id, outcome: r.outcome, recorded_at: r.recorded_at, attestation_id: r.attestation_id}
      )
    )
  end

  @doc "When each of `ids` was last completely erased, as this database records it (a subject with no completed report is not in the map)."
  @spec completed_at(Ecto.Repo.t(), [String.t()]) :: %{String.t() => DateTime.t()}
  def completed_at(repo, ids) do
    from(r in Report, where: r.subject_id in ^ids and r.outcome in ^@completed, group_by: r.subject_id, select: {r.subject_id, max(r.recorded_at)})
    |> repo.all()
    |> Map.new()
  end

  @doc "Whether the entry is an erasure that was started and has not completed."
  @spec pending?(entry()) :: boolean()
  def pending?(%{outcome: outcome}), do: outcome == @pending

  @doc "Write the erasures of `repo` to a new file. `{:ok, number of entries}`; an existing path is `{:error, :eexist}`."
  @spec write(Ecto.Repo.t(), Path.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def write(repo, path) do
    with {:ok, source} <- read_database(repo),
         {:ok, file} <- File.open(path, [:write, :exclusive, :raw]) do
      try do
        with :ok <- File.chmod(path, 0o600),
             :ok <- :file.write(file, encode(source)),
             :ok <- :file.sync(file),
             do: {:ok, length(source.entries)}
      after
        File.close(file)
      end
    end
  end

  @doc false
  @spec encode(source()) :: iodata()
  def encode(%{store_id: store_id, entries: entries}) do
    lines = for e <- entries, do: [e.subject_id, ?\t, e.outcome, ?\t, DateTime.to_iso8601(e.recorded_at), ?\t, e.attestation_id || "-", ?\n]
    [@header, ?\t, @version, ?\t, store_id || "-", ?\n, lines, "end\t", to_string(length(entries)), ?\t, digest(entries), ?\n]
  end

  defp digest(entries), do: entries |> Enum.map(& &1.subject_id) |> Samen.Kms.Reconcile.digest()

  @doc "Read a file `write/2` made. `{:error, {:list_invalid, why}}` when it is not whole."
  @spec read_file(Path.t()) :: {:ok, source()} | {:error, {:list_unreadable, File.posix()} | {:list_invalid, String.t()}}
  def read_file(path) do
    case File.read(path) do
      {:ok, text} -> decode(text)
      {:error, reason} -> {:error, {:list_unreadable, reason}}
    end
  end

  @doc false
  @spec decode(binary()) :: {:ok, source()} | {:error, {:list_invalid, String.t()}}
  def decode(text) do
    with [first | rest] <- String.split(text, "\n"),
         {:header, [@header, @version, store_id]} <- {:header, String.split(first, "\t")},
         {:end, [last | lines]} <- {:end, rest |> Enum.reverse() |> drop_final_newline()},
         {:end, ["end", count, digest]} <- {:end, String.split(last, "\t")},
         {:ok, entries} <- decode_lines(lines, []),
         {:whole, true} <- {:whole, count == to_string(length(entries)) and digest == digest(entries)} do
      {:ok, %{store_id: if(store_id == "-", do: nil, else: store_id), entries: entries}}
    else
      {:header, _} -> invalid("its first line is not that of an erasure list")
      {:end, _} -> invalid("it has no closing line, so it is not complete")
      {:whole, false} -> invalid("the number or the digest in its closing line is not that of its entries")
      {:line, _} -> invalid("a line is not an entry")
    end
  end

  defp drop_final_newline(["" | rest]), do: rest
  defp drop_final_newline(_no_newline_at_the_end), do: []

  defp invalid(why), do: {:error, {:list_invalid, why}}

  # `lines` come last to first; the entries go out in the order of the file
  defp decode_lines([], acc), do: {:ok, acc}

  defp decode_lines([line | rest], acc) do
    with [id, outcome, at, attestation] <- String.split(line, "\t"),
         true <- Kms.valid_subject?(id) and outcome in [@pending | @completed],
         {:ok, at, 0} <- DateTime.from_iso8601(at) do
      decode_lines(rest, [%{subject_id: id, outcome: outcome, recorded_at: at, attestation_id: if(attestation == "-", do: nil, else: attestation)} | acc])
    else
      _ -> {:line, line}
    end
  end
end
