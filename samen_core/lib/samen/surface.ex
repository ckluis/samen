defmodule Samen.Surface do
  @moduledoc false
  # The public surface of a package of Samen: what `docs/compatibility.md` promises for 1.x, as one line per entry, read from the
  # compiled code and the source. `priv/samen/public_surface.txt` of each package holds the committed list, and
  # `mix samen.surface` compares the two (ADR-062).
  #
  # The list is OPEN until a release freezes it: a difference is reported and nothing is refused. Once it is FROZEN (its first line
  # names the version), an entry that is gone is refused until the version's major number is higher, and a new one has to be written
  # into the list, so that it is held from then on.
  #
  #   module / function / macro   a documented module that is not internal (`internal/0`), and its documented functions with each arity a
  #                               default argument gives; a `defdelegate` to a documented function counts as documented
  #   callback / callback!        of a documented behaviour; `!` is one an implementation must have
  #   task / flag                 a Mix task, and each option of it that its documentation names
  #   config                      a key the package reads from the application environment, `<app>` for the host's own
  #   dsl                         a section, entity or option of a Spark extension
  #   table / column              of the tables whose names are the framework's, with a suite's names in a new app
  #   suite / abbrev              the names an app's config, plans and tables refer to
  #   option                      of a route macro of `Samen.Web.Router`
  #   event                       a name in the audit trail (`Samen.AuditChain.Events`)
  #   address                     a page that a mail or another program holds a link to (`Samen.Web.Addresses`)

  @type entry :: String.t()
  @type file :: %{frozen: String.t() | nil, entries: MapSet.t(entry())}

  @relative Path.join(["priv", "samen", "public_surface.txt"])

  # Machinery that is documented for whoever works on samen itself. An app uses it through a Mix task, a macro or the build, and
  # `docs/compatibility.md` names it as not promised. A name that ends with a dot is everything below it, and `*` stands for one or more
  # characters of one part of a name.
  @internal [
    "Samen.CatalogMeaning",
    "Samen.CatalogMeaning.",
    "Samen.Gen.",
    "Samen.Lint.",
    "Samen.NoPlaintextPii.Tiers.",
    "Samen.Pii.Verifiers.",
    "Samen.PiiReads.",
    "Samen.Transformers.",
    "Samen.Verifiers.",
    "Samen.AbbrevRegistry",
    "Samen.Automation.Actions.Webhook.Resolver.Test",
    "Samen.Automation.Actions.WebhookHttpAdapter.Test",
    "Samen.Automation.Definition",
    "Samen.Automation.DispatchWorker",
    "Samen.Automation.NonPiiPredicates",
    "Samen.Automation.RunRecord",
    "Samen.Automation.StepWorker",
    "Samen.Cdc.NeverReadCurrent",
    "Samen.Cdc.NeverReadCurrent.Violation",
    "Samen.Egress.Guard.Resolver.Test",
    "Samen.Jobs.QueueParity",
    "Samen.Kms.AfterRestore",
    "Samen.Kms.Binding",
    "Samen.Kms.Binding.Refused",
    "Samen.Kms.Crypto",
    "Samen.Kms.Export",
    "Samen.Kms.Import",
    "Samen.Kms.Rotation",
    "Samen.Migration.DownCheck",
    "Samen.PiiClassify",
    "Samen.PiiReasonScan",
    "Samen.Vault.DekMemo",
    "Samen.Verifier",
    "Samen.Web.Reads.Adoption",
    "Samen.Web.Reads.Guard.InjectedFault",
    "Samen.Web.Reads.Lint",
    "Samen.Web.Reads.SwallowLint",
    "Samen.Webhook.HttpAdapter.Test",
    "Mix.Tasks.SamenWeb.TestSetup",
    # the pages and what they read: a route macro mounts them
    "Samen.Web.*Live",
    "Samen.Web.*.*Live",
    "Samen.Web.*Controller",
    "Samen.Web.*.*Controller",
    "Samen.Web.*.Reads",
    "Samen.Web.*.*Reads",
    # what the pages of an account and of feedback call
    "Samen.Billing.PlatformWrites",
    "Samen.Identity.AccountDelete",
    "Samen.Identity.EmailChange",
    "Samen.Web.Feedback",
    "Samen.Web.Operator.AccountActions",
    # experimental: usage at a payment provider, before a real account was used
    "Samen.Billing.FakeUsageMirror",
    "Samen.Billing.PlatformUsageMirror",
    "Samen.Billing.UsageMirror",
    "Samen.Billing.UsageReporter",
    # they answer `{:error, :not_implemented}` until somebody builds them
    "Samen.Anchor.S3ObjectLock",
    "Samen.Cdc.ClickHouse",
    "Samen.Delivery.Api",
    "Samen.Delivery.Smtp",
    "Samen.Files.Storage.S3",
    # each writes one migration that an app from before 0.9.0 needs once
    "Mix.Tasks.Samen.Gen.ApiKeyDigestUnique",
    "Mix.Tasks.Samen.Gen.ApiKeyScopes",
    "Mix.Tasks.Samen.Gen.CsatTokenDigestUnique",
    "Mix.Tasks.Samen.Gen.RevealRequests"
  ]

  # promised although the lines above cover them: `use Samen.Web.ListLive` in a page of an app, what a generated page calls, and what a
  # route written by hand names (docs/upgrade/from-v0.1.0.md)
  @kept_modules ["Samen.Web.ListLive"]
  @kept_functions ["function Samen.Web.Settings.Reads.principal_ref/3", "function Samen.Web.Auth.AccountController.resend_verification/2"]

  @doc "The documented modules that are not promised: names, with a dot at the end everything below one, and with `*` for a part of a name."
  @spec internal() :: [String.t()]
  def internal, do: @internal

  @spec internal?(module()) :: boolean()
  def internal?(module) do
    name = inspect(module)
    name not in @kept_modules and Enum.any?(@internal, &covers?(&1, name))
  end

  defp covers?(line, name) do
    cond do
      String.ends_with?(line, ".") -> String.starts_with?(name, line)
      String.contains?(line, "*") -> name =~ Regex.compile!("\\A" <> (line |> String.split("*") |> Enum.map_join("[^.]+", &Regex.escape/1)) <> "\\z")
      true -> line == name
    end
  end

  @spec path(Path.t()) :: Path.t()
  def path(root), do: Path.join(root, @relative)

  # ---------------------------------------------------------------------------
  # The committed list

  @open "# open"
  @frozen "# frozen "

  @spec read!(Path.t()) :: file()
  def read!(root) do
    [first | lines] = root |> path() |> File.read!() |> String.split("\n", trim: true)
    entries = lines |> Enum.reject(&String.starts_with?(&1, "#")) |> MapSet.new()

    case first do
      @open -> %{frozen: nil, entries: entries}
      @frozen <> version -> %{frozen: to_string(Version.parse!(version)), entries: entries}
    end
  end

  @spec encode(file()) :: String.t()
  def encode(%{frozen: frozen, entries: entries}) do
    Enum.join(
      [
        if(frozen, do: @frozen <> frozen, else: @open),
        "# Generated by `mix samen.surface --write`, never edited by hand. What the lines mean: docs/compatibility.md."
        | Enum.sort(entries)
      ],
      "\n"
    ) <> "\n"
  end

  @type difference :: %{breaking: [entry()], gone: [entry()], new: [entry()]}

  @doc """
  What `now` changes against `file` in a package at `version`. `breaking` is what the promise refuses: nothing while the list is open or when
  the major number is higher than the frozen one.
  """
  @spec difference(file(), MapSet.t(entry()), String.t()) :: difference()
  def difference(%{frozen: frozen, entries: listed}, now, version) do
    gone = listed |> MapSet.difference(now) |> Enum.sort()
    new = now |> MapSet.difference(listed) |> Enum.sort()
    held? = frozen != nil and Version.parse!(version).major <= Version.parse!(frozen).major
    breaking = if held?, do: Enum.reject(gone, &now_optional?(&1, now)) ++ Enum.filter(new, &demanded?(&1, listed)), else: []
    %{breaking: breaking, gone: gone, new: new}
  end

  # a callback an implementation no longer needs breaks none
  defp now_optional?("callback! " <> callback, now), do: "callback #{callback}" in now
  defp now_optional?(_entry, _now), do: false

  # a new callback without a default, in a behaviour an app or an adapter may have implemented
  defp demanded?("callback! " <> callback, listed) do
    [_, module] = Regex.run(~r/\A(.+)\.[^.]+\z/, callback)
    "module #{module}" in listed
  end

  defp demanded?(_entry, _listed), do: false

  @doc "Whether the committed list allows `now`: an open list always does; a frozen one has to hold every entry and to be complete."
  @spec check(file(), MapSet.t(entry()), String.t()) :: {:ok, difference()} | {:error, String.t()}
  def check(file, now, version) do
    case difference(file, now, version) do
      %{breaking: [_ | _] = breaking} -> {:error, refusal(file, breaking)}
      %{gone: gone, new: new} when file.frozen != nil and (gone != [] or new != []) -> {:error, "the list is not up to date: run `mix samen.surface --write`.\n" <> lines(gone, "-") <> lines(new, "+")}
      difference -> {:ok, difference}
    end
  end

  @doc "The list to commit for `now`: refused when it would drop what the promise holds."
  @spec update(file(), MapSet.t(entry()), String.t()) :: {:ok, file()} | {:error, String.t()}
  def update(file, now, version) do
    case difference(file, now, version) do
      %{breaking: []} -> {:ok, %{file | entries: now}}
      %{breaking: breaking} -> {:error, refusal(file, breaking)}
    end
  end

  @doc "The list as the release `version` freezes it: 1.0.0 or higher, and no pre-release."
  @spec freeze(file(), MapSet.t(entry()), String.t()) :: {:ok, file()} | {:error, String.t()}
  def freeze(file, now, version) do
    case Version.parse!(version) do
      %{major: major, pre: []} when major >= 1 -> with {:ok, file} <- update(file, now, version), do: {:ok, %{file | frozen: version}}
      _ -> {:error, "version #{version} freezes no list: that takes 1.0.0 or a higher version that is no pre-release"}
    end
  end

  defp refusal(file, breaking) do
    "this breaks what #{file.frozen} promised (docs/compatibility.md). Keep the entry and deprecate it, give a new callback a default, " <>
      "or wait for the next major version.\n" <> lines(breaking, "!")
  end

  defp lines(entries, mark), do: Enum.map_join(entries, fn entry -> "  #{mark} #{entry}\n" end)

  # ---------------------------------------------------------------------------
  # The list of now

  @doc "Every entry of the package `app`, whose sources are under `root`. Its modules must be compiled with their documentation."
  @spec entries(atom(), Path.t()) :: MapSet.t(entry())
  def entries(app, root) do
    modules = modules(app, root)
    promised = Enum.reject(modules, &internal?/1)
    kept = for module <- modules, internal?(module), entry <- documented(module), entry in @kept_functions, do: entry
    switches = switches(root)

    [
      Enum.flat_map(promised, &documented/1),
      Enum.flat_map(promised, &task(&1, switches)),
      Enum.flat_map(modules, &dsl/1),
      Enum.flat_map(modules, &table/1),
      config(app, root),
      kept,
      if(app == :samen_core, do: Enum.map(Samen.AuditChain.Events.all(), &"event #{&1}"), else: []),
      if(app == :samen_web, do: route_options(root) ++ addresses(), else: []),
      if(app == :samen_core, do: names(), else: [])
    ]
    |> Enum.concat()
    |> MapSet.new()
  end

  # the modules that come from the package's `lib/`, without the ones that serve its tests
  defp modules(app, root) do
    _ = Application.load(app)
    {:ok, modules} = :application.get_key(app, :modules)
    lib = Path.join(Path.expand(root), "lib") <> "/"

    for module <- modules, Code.ensure_loaded?(module), String.starts_with?(to_string(module.module_info(:compile)[:source]), lib),
        not String.starts_with?(inspect(module), "SamenCore."),
        do: module
  end

  defp documented(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, %{}, _, docs} -> ["module #{inspect(module)}" | Enum.flat_map(docs, &member(module, &1))]
      {:docs_v1, _, _, _, _none_or_hidden, _, _} -> []
      {:error, reason} -> raise "#{inspect(module)} has no documentation chunk (#{inspect(reason)}); compile the package with docs"
    end
  end

  # `use Samen.UI` calls these: the documentation is at the function they lead to
  defp member(module, {{:function, _, _} = key, line, signature, :none, %{delegate_to: {target, name, arity}} = meta}) do
    with true <- Code.ensure_loaded?(target),
         {:docs_v1, _, _, _, _, _, docs} <- Code.fetch_docs(target),
         {_, _, _, %{} = doc, _} <- List.keyfind(docs, {:function, name, arity}, 0) do
      member(module, {key, line, signature, doc, Map.delete(meta, :delegate_to)})
    else
      _ -> []
    end
  end

  defp member(module, {{kind, name, arity}, _, _, %{}, meta}) when kind in [:function, :macro] do
    for n <- (arity - Map.get(meta, :defaults, 0))..arity, do: "#{kind} #{inspect(module)}.#{name}/#{n}"
  end

  defp member(module, {{kind, name, arity}, _, _, doc, _}) when kind in [:callback, :macrocallback] and doc != :hidden do
    optional = if function_exported?(module, :behaviour_info, 1), do: module.behaviour_info(:optional_callbacks), else: []
    key = if kind == :macrocallback, do: {:"MACRO-#{name}", arity + 1}, else: {name, arity}
    ["#{if key in optional, do: "callback", else: "callback!"} #{inspect(module)}.#{name}/#{arity}"]
  end

  defp member(_module, _doc), do: []

  # ---------------------------------------------------------------------------
  # Mix tasks

  defp task(module, switches) do
    with "Mix.Tasks." <> _ <- inspect(module), {:docs_v1, _, _, _, %{"en" => doc}, _, _} <- Code.fetch_docs(module) do
      name = Mix.Task.task_name(module)
      # an option in the command of another task is that task's
      own = Regex.replace(~r/mix (?!#{Regex.escape(name)}(?![\w.]))samen\.[^`\n]*/, doc, "")
      named = ~r/--([a-z][a-z0-9-]*)/ |> Regex.scan(own, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
      ["task #{name}" | for(flag <- named, String.replace_prefix(flag, "no-", "") in switches, do: "flag #{name} --#{flag}")]
    else
      _ -> []
    end
  end

  # every option name the package gives to OptionParser: the keys of a `strict:` list, of a `@...switches` attribute and of a call of `Samen.Gen.Args.parse!`
  defp switches(root) do
    for ast <- sources(root), key <- collect(ast, &switch_keys/1), uniq: true, do: key |> to_string() |> String.replace("_", "-")
  end

  defp switch_keys({:strict, list}) when is_list(list), do: keys(list)

  defp switch_keys({:@, _, [{name, _, [list]}]}) when is_list(list) do
    if name |> to_string() |> String.ends_with?("switches"), do: keys(list), else: []
  end

  defp switch_keys({{:., _, [{:__aliases__, _, args}, :parse!]}, _, [_task, _argv, list | _]}) when is_list(list) do
    if List.last(args) == :Args, do: keys(list), else: []
  end

  defp switch_keys(_node), do: []

  defp keys(list), do: for({key, _} when is_atom(key) <- list, do: key)

  # ---------------------------------------------------------------------------
  # Route macros

  @opts_readers [:get, :get_lazy, :fetch, :fetch!, :has_key?, :pop, :pop!, :keyword?, :take]

  # the options a route macro reads from its `opts`, itself or through a function of the router it gives them to
  defp route_options(root) do
    ast = root |> Path.join("lib/samen/web/router.ex") |> File.read!() |> Code.string_to_quoted!()

    definitions =
      ast
      |> collect(fn
        {kind, _, [head, body]} when kind in [:def, :defp, :defmacro] -> [{kind, defined(head), body}]
        _ -> []
      end)

    read = fn name -> for {_, ^name, body} <- definitions, key <- collect(body, &option_keys/1), uniq: true, do: key end

    for {:defmacro, name, body} <- definitions, String.starts_with?(to_string(name), "samen_"),
        key <- read.(name) ++ Enum.flat_map(collect(body, &given_opts/1), read), uniq: true,
        do: "option #{name} #{key}:"
  end

  defp defined({:when, _, [head | _]}), do: defined(head)
  defp defined({name, _, _}), do: name

  defp option_keys({:|>, _, [{:opts, _, _}, {{:., _, [{:__aliases__, _, [:Keyword]}, reader]}, _, args}]}) when reader in @opts_readers, do: args |> hd() |> List.wrap()
  defp option_keys({{:., _, [{:__aliases__, _, [:Keyword]}, reader]}, _, [{:opts, _, _}, key | _]}) when reader in @opts_readers, do: List.wrap(key)
  defp option_keys(_node), do: []

  defp given_opts({{:., _, [{:__aliases__, _, _}, name]}, _, args}) when is_list(args), do: given_opts({name, [], args})
  defp given_opts({name, _, args}) when is_atom(name) and is_list(args), do: if(Enum.any?(args, &match?({:opts, _, _}, &1)), do: [name], else: [])
  defp given_opts(_node), do: []

  # samen_core does not know samen_web when it is compiled
  defp addresses, do: for({method, path} <- apply(Module.concat(Samen.Web, Addresses), :all, []), do: "address #{method} #{path}")

  # ---------------------------------------------------------------------------
  # Config keys

  # seams of the tests and of a harness: read by the code, set by no app
  @seams [
    :binding_test_seams,
    :impersonation_audit_fault,
    :mcp_ash_alone_for_test,
    :partition_move_clock,
    :read_fault_seam,
    :read_faults,
    :recorded_lost_reader,
    :start_repo?,
    :telemetry_handler_lister,
    :wide_event_schema_override
  ]

  # read to refuse it by name: `Samen.HostDomains`
  @refused {:samen_core, :ash_domains}

  @readers [:get_env, :fetch_env, :fetch_env!, :compile_env, :compile_env!]

  defp config(app, root) do
    for ast <- sources(root), entry <- config_of(ast, app), uniq: true, do: entry
  end

  # one file: the module names, aliases and attributes it reads keys through
  defp config_of(ast, app) do
    attributes = collect(ast, fn
      {:@, _, [{name, _, [value]}]} when is_atom(value) or (is_tuple(value) and elem(value, 0) in [:__aliases__, :__MODULE__]) -> [{name, value}]
      _ -> []
    end)

    aliases = collect(ast, &aliases/1)
    collect_in_module(ast, nil, fn node, module -> read_key(node, app, %{module: module, attributes: Map.new(attributes), aliases: Map.new(aliases)}) end)
  end

  defp read_key({:|>, _, [target, {{:., _, [{:__aliases__, _, [:Application]}, reader]}, _, args}]}, app, scope) when reader in @readers,
    do: read([target | args], app, scope)

  defp read_key({{:., _, [{:__aliases__, _, [:Application]}, reader]}, _, [_, _ | _] = args}, app, scope) when reader in @readers, do: read(args, app, scope)
  # `Samen.Repo` reads the keys it is called with, and `:repo`
  defp read_key({{:., _, [module, reader]}, _, [keys | _]}, app, scope) when reader in [:configured, :configured!, :compiled!] do
    if value(module, scope) == Samen.Repo, do: for(key <- List.wrap(keys), is_atom(key), entry <- read([:samen_core, key], app, scope), do: entry), else: []
  end

  defp read_key(_node, _app, _scope), do: []

  # `compile_env(env, app, key, default)` in a macro has the environment first
  defp read([{name, _, context} | rest], app, scope) when name in [:env, :caller, :__CALLER__, :__ENV__] and is_atom(context), do: read(rest, app, scope)

  defp read([target, key | _], app, scope) do
    with name when name != nil <- target_app(value(target, scope), app), key when is_atom(key) and key != nil and key not in @seams and {name, key} != @refused <- value(key, scope) do
      ["config #{name} #{inspect(key)}"]
    else
      _ -> []
    end
  end

  defp read(_args, _app, _scope), do: []

  defp target_app(name, app) when name in [:samen_core, :samen_web] or name == app, do: name
  # another library's application
  defp target_app(name, _app) when is_atom(name) and name != nil, do: nil
  defp target_app({name, _, context}, _app) when is_atom(name) and is_atom(context), do: "<app>"
  defp target_app(_other, _app), do: nil

  defp value({:__MODULE__, _, _}, scope), do: scope.module
  defp value({:@, _, [{name, _, nil}]}, scope) when is_map_key(scope.attributes, name), do: value(scope.attributes[name], scope)
  defp value({:__aliases__, _, [first | rest]}, scope) when is_atom(first), do: Module.concat([Map.get(scope.aliases, first, first) | rest])
  defp value(other, _scope), do: other

  defp aliases({:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, names}]}),
    do: for({:__aliases__, _, parts} <- names, do: {List.last(parts), Module.concat(base ++ parts)})

  defp aliases({:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, [as]}]]}), do: [{as, Module.concat(parts)}]
  defp aliases({:alias, _, [{:__aliases__, _, parts} | _]}), do: [{List.last(parts), Module.concat(parts)}]
  defp aliases(_node), do: []

  # ---------------------------------------------------------------------------
  # The resource DSL

  defp dsl(module) do
    if function_exported?(module, :sections, 0) and function_exported?(module, :transformers, 0),
      do: Enum.flat_map(module.sections(), &section(inspect(module), &1)),
      else: []
  end

  defp section(above, section) do
    here = "#{above} #{section.name}"

    ["dsl #{here}"] ++
      options(here, section.schema) ++
      Enum.flat_map(section.entities, &entity(here, &1)) ++ Enum.flat_map(section.sections, &section(here, &1))
  end

  defp entity(above, entity) do
    here = "#{above} #{entity.name}"
    nested = for {_field, entities} <- entity.entities, nested <- List.wrap(entities), line <- entity(here, nested), do: line
    ["dsl #{here}"] ++ options(here, entity.schema) ++ nested
  end

  defp options(here, schema), do: for({name, _} <- schema, do: "dsl #{here} #{name}:")

  # ---------------------------------------------------------------------------
  # Tables and names

  defp table(module) do
    with true <- function_exported?(module, :__schema__, 1), table when is_binary(table) and table != "" <- module.__schema__(:source) do
      ["table #{table}" | for(field <- module.__schema__(:fields), do: "column #{table}.#{module.__schema__(:field_source, field)}")]
    else
      _ -> []
    end
  end

  defp names do
    reserved = Samen.Suite.Reserved
    suites = for {_, module} <- reserved.load(), uniq: true, do: "suite " <> (module |> String.split(".") |> Enum.drop(-1) |> Enum.join("."))
    abbrevs = for {abbrev, module} <- Map.merge(reserved.kernel(), reserved.load()), do: "abbrev #{abbrev} #{module}"
    suites ++ abbrevs ++ for(table <- Samen.Schema.TableCoverage.framework_tables(), not String.starts_with?(table, "oban_"), do: "table #{table}")
  end

  # ---------------------------------------------------------------------------
  # Reading the source

  defp sources(root) do
    for file <- Path.wildcard(Path.join(root, "lib/**/*.ex")), do: file |> File.read!() |> Code.string_to_quoted!(emit_warnings: false, file: file)
  end

  defp collect(ast, fun) do
    {_, found} = Macro.prewalk(ast, [], fn node, found -> {node, [fun.(node) | found]} end)
    List.flatten(found)
  end

  # as `collect/2`, with the module the node is in
  defp collect_in_module({:defmodule, _, [{:__aliases__, _, parts}, body]}, outer, fun) do
    module = Module.concat([outer | parts] |> Enum.reject(&is_nil/1))
    collect_in_module(body, module, fun)
  end

  defp collect_in_module(node, module, fun), do: fun.(node, module) ++ Enum.flat_map(children(node), &collect_in_module(&1, module, fun))

  defp children({form, _, args}) when is_list(args), do: [form | args]
  defp children({left, right}), do: [left, right]
  defp children(list) when is_list(list), do: list
  defp children(_leaf), do: []
end
