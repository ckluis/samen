defmodule Mix.Tasks.Samen.Sequences.Convert do
  @shortdoc "Makes a workflow of each sequence of an Outreach mount; without an option it changes nothing."

  @moduledoc """
  `mix samen.sequences.convert` says what making workflows of the stored sequences would do (ADR-061 §9, `docs/upgrade/from-v0.1.0.md` step D62).
  Without `--apply` it changes nothing.

      mix samen.sequences.convert --domain MyApp.Outreach
      mix samen.sequences.convert --domain MyApp.Outreach --apply

  `--domain` is the module that says `use Samen.Scopes.Outreach`. `--repo` names the repo when the configuration does not.

  It prints one line for each sequence: what becomes of it, how many emails it has, how many enrollments are open, and the owner its workflow gets.
  A line holds ids and counts; names and texts are not printed. The last line counts the enrollments that are open in all sequences: they are not
  converted, and the sequences finish them. A sequence that stays as it is has its reason on its line; the command can be run again.

  On a release without Mix, call `dry_run/1`, `apply/1` and `open/1` of `Samen.Sequences.Convert`.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status
  alias Samen.Sequences.Convert

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [domain: :string, repo: :string, apply: :boolean])
    if rest != [], do: Mix.raise("unexpected argument(s) #{inspect(rest)}")
    domain = opts[:domain] || Mix.raise("pass --domain, the module that says `use Samen.Scopes.Outreach`")
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    opts |> Status.resolve_repo() |> Status.start_repo!()
    domain |> String.split(".") |> Module.concat() |> lines(opts[:apply] || false) |> Enum.each(fn line -> Mix.shell().info(line) end)
  end

  @doc false
  @spec lines(module(), boolean()) :: [String.t()]
  def lines(domain, apply?) do
    with {:ok, rows} <- if(apply?, do: Convert.apply(domain), else: Convert.dry_run(domain)), {:ok, open} <- Convert.open(domain) do
      count = Enum.frequencies_by(rows, & &1.state)
      done = if apply?, do: "#{count[:converts] || 0} converted", else: "#{count[:converts] || 0} would be converted; nothing was changed"

      ["#{length(rows)} sequence(s): #{done}; #{count[:converted] || 0} are workflows already, #{count[:stays] || 0} stay"] ++
        Enum.map(rows, &line/1) ++ ["#{open} enrollment(s) are open; the sequences finish them"]
    else
      {:error, :unknown_mount} -> Mix.raise("#{inspect(domain)} is no module that says `use Samen.Scopes.Outreach`")
      {:error, :no_automation_module} -> Mix.raise("no workflow resource: list Samen.Scopes.Automation in :host_domains, set `config :samen_core, Samen.Automation, workflow_module: ...`")
    end
  end

  defp line(row) do
    more = if row.state == :converts, do: ", owner #{row.owner_id}", else: if(row.reason, do: ": #{row.reason}", else: "")
    "#{row.state} sequence #{row.id} org #{row.org_id}, #{row.emails} email(s), #{row.open} open#{more}"
  end
end
