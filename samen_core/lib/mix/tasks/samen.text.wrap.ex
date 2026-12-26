defmodule Mix.Tasks.Samen.Text.Wrap do
  @shortdoc "Put the plain texts of templates into Gettext; prints what is left for a person."

  @moduledoc """
  `mix samen.text.wrap --backend MyApp.Gettext lib/my_app_web/contacts_live.ex …` — changes the named files in place: `Contacts` becomes
  `{gettext("Contacts")}` and `title="Save"` becomes `title={gettext("Save")}`, and the module gets `use Gettext, backend: MyApp.Gettext`. A directory
  stands for the `.ex` files in it.

  It leaves what needs a person and prints it with its line: sentences with a value or a tag in them, texts in expressions, and everything outside a
  template (`Samen.Lint.Text.Wrap`). Afterwards run the tests, and `mix samen.verify.text --write-baseline`.
  """
  use Mix.Task

  alias Samen.Lint.Text.Wrap

  @task_name "samen.text.wrap"

  @impl Mix.Task
  def run(argv) do
    {opts, paths} = Samen.Gen.Args.parse!(@task_name, argv, [backend: :string], &File.exists?/1)
    backend = opts[:backend] || Mix.raise("mix #{@task_name}: --backend names the Gettext backend of these files, such as MyApp.Gettext")
    unless String.match?(backend, ~r/\A[A-Z]\w*(\.[A-Z]\w*)*\z/), do: Mix.raise("mix #{@task_name}: #{inspect(backend)} is not a module")
    if paths == [], do: Mix.raise("mix #{@task_name}: name the files or directories to change")
    # The dependencies, for LiveView's parser, without compiling the app.
    Mix.Task.run("loadpaths")

    # All files are read before the first is written: a template that cannot be read changes nothing.
    changes = for path <- Enum.flat_map(paths, &files/1), source = File.read!(path), do: {path, source, Wrap.wrap(source, path, backend)}

    for {path, source, {changed, count, left}} <- changes do
      if changed != source, do: File.write!(path, changed)
      if count > 0 or left != [], do: Mix.shell().info("#{path}: #{count} text(s) into Gettext, #{length(left)} left")
      for text <- left, do: Mix.shell().info("  #{path}:#{text.line} #{inspect(text.text)}: #{text.why}")
    end

    :ok
  end

  defp files(path), do: if(File.dir?(path), do: Path.wildcard(Path.join(path, "**/*.ex")), else: [path])
end
