defmodule Samen.Suites do
  @moduledoc """
  Which suites of the framework this app uses (ADR-059).

  A suite the app lists in `config :samen_core, :host_domains` is on. One line switches some off, for the whole app:

      config :samen_core, Samen.Suites, off: [:billing, :chat]

  Without the line nothing is off. The line may stand in `config/config.exs` or in `config/runtime.exs`. It is read when the app
  starts, and a change takes a restart: the schedules are built at the start.

  ## What off means

  The suite's tables, rows and schema steps stay, and so do export, erasure and retention, which read `Samen.HostDomains.registry/0`.
  Every call to a resource of the suite that Ash authorizes is refused (`Samen.Policy.SuiteOff`), and its scans find nothing and are not
  scheduled. Code that passes `authorize?: false` meets no policy: such code asks `on_for?/3` itself.

  Billing and Support hold the operator organisation's own book and desk as well. The operator organisation
  (`config :my_app, :operator_org_id`) goes on with them while they are off for everybody else (`operator_side?/1`).
  What people write to whoever runs the app (`Samen.Scopes.Support.Feedback`) goes on for every organisation.

  The framework's pages of the suite answer 404 and no menu names them (`Samen.Web.SuiteGate`, which a page of the app can use too). The API
  answers 404 for its paths when the app's endpoint has `Samen.Api.SuiteGate`. Search, files and the scopes of a new API key leave it out, and
  the framework's workers send nothing for it.

  Automation holds its runs, and starts none. An action of a workflow, a tool of an agent and an MCP tool of the suite are not offered, and a call to one is refused
  (`c:Samen.Automation.Action.suite/0`). `mix samen.verify.suite_gates` finds what does not ask.

  ## Experimental

  A suite that no page of the framework shows is experimental (`experimental?/1`): its tables, its rows and its schema steps are kept as those of every
  suite, and the names of its actions and of its API may change in a minor release. `mix samen.suites` says which ones are.

  ## Refused at the start

  `boot_check!/0` stops the start of an app whose line names an unknown suite or one that is always on, switches off a suite that
  another one needs, or switches off a suite the app still mounts in a module of its own. The message says what to write.
  """

  defmodule Refused do
    @moduledoc "The app does not start: its `config :samen_core, Samen.Suites` cannot be followed. The message says what to write."
    defexception [:message]
  end

  alias Samen.HostDomains

  # The ids are stored by apps and never change. `mark` is a resource only this scope has: a domain of the app with a framework
  # resource of that name is the app's own mount of the scope.
  @switchable [
    billing: %{module: Samen.Scopes.Billing, mark: Invoice, operator_side?: true},
    support: %{module: Samen.Scopes.Support, mark: Ticket, operator_side?: true},
    work: %{module: Samen.Scopes.Work, mark: Task},
    calendar: %{module: Samen.Scopes.Calendar, mark: Event},
    docs: %{module: Samen.Scopes.Docs, mark: Doc, experimental?: true},
    tags: %{module: Samen.Scopes.Tags, mark: Tagging},
    locations: %{module: Samen.Scopes.Locations, mark: Location, experimental?: true},
    analytics: %{module: Samen.Scopes.Analytics, mark: ProductEvent},
    views: %{module: Samen.Scopes.Views, mark: SavedView},
    crm: %{module: Samen.Scopes.Crm, mark: Opportunity},
    sales_ops: %{module: Samen.Scopes.SalesOps, mark: Lead, needs: [:crm], experimental?: true},
    marketing: %{module: Samen.Scopes.Marketing, mark: Campaign},
    outreach: %{module: Samen.Scopes.Outreach, mark: Enrollment, needs: [:crm]},
    mailbox: %{module: Samen.Scopes.Mailbox, mark: MailMessage},
    automation: %{module: Samen.Scopes.Automation, mark: Workflow},
    chat: %{module: Samen.Scopes.Chat, mark: ChatThread},
    cms: %{module: Samen.Scopes.Cms, mark: Page}
  ]

  @kernel [identity: Samen.Scopes.Identity, primitives: Samen.Scopes.Primitives, approvals: Samen.Scopes.Approvals]

  # The one resource that stays on while its suite is off, for every organisation: feedback is what people write to whoever runs the app, about the
  # app itself. Switching off the help desk an app offers its customers says nothing about that, and without this line nobody could say what is
  # wrong with an app that has no desk. Every other resource of Support follows the switch.
  @for_everybody [Samen.Scopes.Support.Feedback]

  @ids Keyword.keys(@switchable)
  @kernel_ids Keyword.keys(@kernel)
  @by_module Map.new(for({id, %{module: module}} <- @switchable, do: {module, id}) ++ for({id, module} <- @kernel, do: {module, id}))

  @type id :: atom()
  @type state :: %{
          id: id(),
          module: module(),
          present: boolean(),
          on: boolean(),
          always_on: boolean(),
          own_mounts: [module()],
          needs: [id()],
          needed_by: [id()]
        }

  @doc "The suites that can be off, by id. The ids do not change."
  @spec ids() :: [id()]
  def ids, do: @ids

  @doc "The suites that are always on."
  @spec always_on() :: [id()]
  def always_on, do: @kernel_ids

  @doc "The suites that `id` cannot work without."
  @spec needs(id()) :: [id()]
  def needs(id), do: Map.get(@switchable[id] || %{}, :needs, [])

  @doc "Whether the operator organisation goes on with the suite while it is off."
  @spec operator_side?(id()) :: boolean()
  def operator_side?(id), do: Map.get(@switchable[id] || %{}, :operator_side?, false)

  @doc "Whether the suite is experimental: no page of the framework shows it, and its actions and API may change in a minor release."
  @spec experimental?(id()) :: boolean()
  def experimental?(id), do: Map.get(@switchable[id] || %{}, :experimental?, false)

  @doc false
  # The resources that stay on while their suite is off (`@for_everybody`).
  def for_everybody, do: @for_everybody

  @doc """
  The id of the suite that `module` is, or whose resource it is; `nil` for everything else, an app's own mount of a scope included.
  """
  @spec id_of(module()) :: id() | nil
  def id_of(module) when is_atom(module) do
    case @by_module do
      %{^module => id} -> id
      _ -> module |> domain() |> domain_id()
    end
  end

  defp domain(module), do: if(Spark.Dsl.is?(module, Ash.Resource), do: Ash.Resource.Info.domain(module), else: module)

  defp domain_id(nil), do: nil

  defp domain_id(domain) do
    # a domain compiled to stand in for a suite says which one
    @by_module[domain] || if(Code.ensure_loaded?(domain) and function_exported?(domain, :__samen_suite_id__, 0), do: domain.__samen_suite_id__())
  end

  @doc """
  Whether a suite, a domain or a resource is in use. Whatever belongs to no suite is. Raises `Samen.Suites.Refused` while the config
  cannot be read, so a mistake in it never reads as "on".
  """
  @spec on?(id() | module()) :: boolean()
  def on?(id_or_module) do
    case off() do
      [] -> true
      _off when id_or_module in @for_everybody -> true
      off -> (if(id_or_module in @ids or id_or_module in @kernel_ids, do: id_or_module, else: id_of(id_or_module))) not in off
    end
  end

  @doc """
  Whether a suite, a domain or a resource is in use for `actor`: `on?/1`, or the operator organisation's side of a suite that has one
  (`operator_side?/1`). Code that acts for a person without Ash's authorization asks this.
  """
  @spec on_for?(id() | module(), map() | nil, module()) :: boolean()
  def on_for?(id_or_module, actor, repo), do: on?(id_or_module) or operator?(id_or_module, actor, repo)

  defp operator?(id_or_module, %{org_id: org_id}, repo) when is_binary(org_id) do
    id = if id_or_module in @ids, do: id_or_module, else: id_of(id_or_module)
    operator_side?(id) and org_id == operator_org_id(repo)
  end

  defp operator?(_id_or_module, _actor, _repo), do: false

  @doc "The suites the config switches off, in the order of `ids/0`."
  @spec off() :: [id()]
  def off do
    case Application.get_env(:samen_core, __MODULE__, []) do
      [] -> []
      config -> read(config)
    end
  end

  # kept under the value it was read from, so another value is read anew
  defp read(config) do
    case :persistent_term.get(__MODULE__, nil) do
      {^config, off} ->
        off

      _ ->
        off = parse!(config)
        :persistent_term.put(__MODULE__, {config, off})
        off
    end
  end

  defp parse!(config) do
    unless Keyword.keyword?(config) and Keyword.keys(config) -- [:off] == [] and is_list(config[:off] || []) and Enum.all?(config[:off] || [], &is_atom/1),
      do: refuse!("it takes `off:` with a list of suites, for example `off: [:billing]`, and has #{inspect(config)}")

    given = config[:off] || []

    for id <- given do
      cond do
        id in @ids -> :ok
        id in @kernel_ids -> refuse!("#{inspect(id)} is always on: the framework itself works with it. Remove it from `off:`")
        true -> refuse!("there is no suite #{inspect(id)}#{nearest(id)}. The suites that can be off: #{list(@ids)}")
      end
    end

    Enum.filter(@ids, &(&1 in given))
  end

  defp nearest(id) do
    near = Enum.max_by(@ids, &String.jaro_distance(to_string(&1), to_string(id)))
    if String.jaro_distance(to_string(near), to_string(id)) > 0.75, do: " (#{inspect(near)}?)", else: ""
  end

  @doc "The domains of the app without the suites that are off: what a menu, an API or a schedule shows. The app's data is `Samen.HostDomains.registry/0`."
  @spec on_domains() :: [module()]
  def on_domains, do: Enum.filter(HostDomains.registry(), &on?/1)

  @doc """
  Every suite: whether the app lists it (`present`), whether it is on, and what it needs. `own_mounts` are the domains of the app that mount
  the suite's scope in a module of their own: they work, and have no switch.
  """
  @spec status() :: [state()]
  def status do
    present = present()
    off = off()

    for {id, module} <- @kernel ++ for({id, suite} <- @switchable, do: {id, suite.module}) do
      %{
        id: id,
        module: module,
        present: Map.has_key?(present, id),
        on: Map.has_key?(present, id) and id not in off,
        always_on: id in @kernel_ids,
        own_mounts: if(id in @ids, do: own_mounts(id), else: []),
        needs: needs(id),
        needed_by: for(other <- @ids, id in needs(other), do: other)
      }
    end
  end

  # the suites the app lists, id => domain; a mount in the app's own module is none
  defp present, do: for(domain <- HostDomains.registry(), id = domain_id(domain), into: %{}, do: {id, domain})

  @doc """
  Raises `Samen.Suites.Refused` when the config cannot be followed. An app calls it at its start through
  `Samen.Schema.Status.checked/4` and `Samen.Jobs.install_defaults/1`.
  """
  @spec boot_check!() :: :ok
  def boot_check! do
    off = off()
    present = present()

    unmet = for id <- @ids, id not in off, Map.has_key?(present, id), needed <- needs(id), needed in off, do: {id, needed}
    mounted = for id <- off, domain <- own_mounts(id), do: {id, domain}

    case {unmet, mounted} do
      {[], []} ->
        :ok

      {[{id, needed} | _], _} ->
        refuse!("#{inspect(id)} is on and needs #{inspect(needed)}, which is off. Add #{inspect(id)} to `off:`, or remove #{inspect(needed)}")

      {[], [{id, domain} | _]} ->
        refuse!(
          "#{inspect(id)} is off, and #{inspect(domain)} is this app's own mount of it, which has no switch. Move it to " <>
            "#{inspect(@switchable[id].module)} first (docs/upgrade/from-v0.1.0.md), or remove #{inspect(id)}"
        )
    end
  end

  defp own_mounts(id) do
    mark = @switchable[id].mark |> Module.split() |> List.last()

    for domain <- HostDomains.registry(), domain_id(domain) == nil, Spark.Dsl.is?(domain, Ash.Domain),
        Enum.any?(Ash.Domain.Info.resources(domain), &(Samen.Info.framework?(&1) and List.last(Module.split(&1)) == mark)),
        do: domain
  end

  @doc """
  The app's own resources with a relationship to a resource of a suite that is off, as `{resource, relationship, suite}`. The key in the
  row stays valid; loading the relationship is refused.
  """
  @spec linked([id()]) :: [{module(), atom(), id()}]
  def linked(ids \\ off()) do
    for domain <- HostDomains.registry(), domain_id(domain) == nil, resource <- Ash.Domain.Info.resources(domain),
        relationship <- Ash.Resource.Info.relationships(resource), id = id_of(relationship.destination), id in ids,
        do: {resource, relationship.name, id}
  end

  @doc false
  # The names a stored row can carry for the resources that are not in use for the organisation (`Samen.Suite.Names`).
  def off_names(org_id, repo) do
    for domain <- HostDomains.registry(), not on_for?(domain, %{org_id: org_id}, repo), resource <- Ash.Domain.Info.resources(domain), not on?(resource),
        name <- Samen.Suite.Names.names_of(resource),
        do: name
  end

  @doc false
  # The operator organisation of this app. The repo of the suites belongs to the app, and so does the setting.
  def operator_org_id(repo) do
    with id when not is_binary(id) <- Application.get_env(repo.config()[:otp_app], :operator_org_id), do: nil
  end

  defp list(ids), do: Enum.map_join(ids, ", ", &inspect/1)
  defp refuse!(reason), do: raise(Refused, message: "config :samen_core, Samen.Suites: #{reason}.")
end
