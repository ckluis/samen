defmodule Samen.Web.Automation.StartOn do
  @moduledoc false
  # "Start a workflow" on the page of one record (ADR-061 §6). The page takes three lines:
  #
  #     socket |> StartOn.offer(Company, company.id)          # in its load, after `Samen.Web.TenantActor.assign_actor/2`
  #     <StartOn.start_on start_on={@start_on} admin={@can_admin} />
  #
  # It offers an admin the workflows that are started by hand and are about this type of record, and renders nothing when there are
  # none or the app runs no workflows.
  #
  # The click is answered here, by a `:handle_event` hook that runs after the one that looks up again who acts, so a person who is
  # no admin any more is refused. The record is the one the page showed, not a value of the form; the workflow is looked up again
  # among those offered, and `Samen.Automation.trigger_manual/2` reads the record as that person before anything is started.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  require Ash.Query

  alias Samen.Automation
  alias Samen.Suite.Names
  alias Samen.Web.{Automation.Live, Mount, TenantActor}
  alias Samen.Web.Reads.Guard

  # A record page offers this many workflows, by name.
  @most 50

  @doc "Offer the workflows for the record `id` of `resource`. Without an id, or for somebody who is no admin, there are none."
  @spec offer(Phoenix.LiveView.Socket.t(), module() | nil, term()) :: Phoenix.LiveView.Socket.t()
  def offer(socket, resource, id) do
    socket
    |> TenantActor.attach_once(:samen_start_on, :handle_event, &__MODULE__.answer/3)
    |> assign(start_on: %{resource: resource, id: id, workflows: offered(socket, resource, id), said: nil, runs: nil})
  end

  @doc "What a page that shows no record assigns."
  @spec none(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def none(socket), do: assign(socket, start_on: nil)

  defp offered(socket, resource, id) do
    with true <- Samen.Suites.on?(:automation) and is_binary(id) and not is_nil(resource) and TenantActor.admin?(socket), workflow when not is_nil(workflow) <- Automation.workflow_module() do
      names = Names.names_of(resource)
      scope = socket.assigns.acting_scope

      :automation_start_offered
      |> Guard.run(scope, fn ->
        workflow
        |> Ash.Query.filter(trigger_kind == :manual and status == :active and is_nil(disabled_by_operator_at) and resource_key in ^names)
        |> Ash.Query.sort(:name)
        |> Ash.Query.limit(@most)
        |> Ash.read!(scope: scope)
      end)
      |> Guard.value([])
    else
      _nobody_or_nothing -> []
    end
  end

  @doc false
  def answer("start_workflow", params, %{assigns: %{start_on: %{resource: resource, id: id} = start_on}} = socket) do
    said =
      cond do
        not TenantActor.admin?(socket) -> {:error, gettext("Only an admin can start a workflow. Nothing was started.")}
        workflow = Enum.find(offered(socket, resource, id), &(&1.id == params["workflow"])) -> start(socket, workflow, id)
        true -> {:error, gettext("Choose a workflow that is active. Nothing was started.")}
      end

    {:halt, assign(socket, start_on: %{start_on | said: said, workflows: offered(socket, resource, id), runs: runs(socket, params["workflow"], said)})}
  end

  def answer("start_workflow", _params, socket), do: {:halt, socket}
  def answer(_event, _params, socket), do: {:cont, socket}

  defp start(%{assigns: %{acting_scope: acting, samen_mount: mount, org_id: org_id}}, workflow, id) do
    attrs = %{workflow_id: workflow.id, org_id: org_id, resource_key: workflow.resource_key, record_id: id}

    case Automation.trigger_manual(attrs, scope: TenantActor.write_scope(mount, org_id, acting)) do
      # The engine decides whether a run begins: a workflow that can wait has one open run for a record.
      {:ok, _queued} -> {:ok, Samen.UI.Sentence.fill(gettext("<workflow/> is starting. If a run of it is still open for this record, no second one begins."), workflow: workflow.name)}
      {:error, :record_not_found} -> {:error, gettext("This record is not there any more. Nothing was started.")}
      {:error, _reason} -> {:error, gettext("The workflow could not be started. Try again.")}
    end
  end

  defp runs(%{assigns: %{samen_mount: %Mount{} = mount, org_id: org_id}}, workflow_id, {:ok, _text}),
    do: Live.mounted_path(mount) && Live.runs_path(mount, org_id, workflow_id)

  defp runs(_socket, _workflow_id, _refused), do: nil

  @doc "Whether the page has anything to show here."
  @spec shown?(map() | nil, boolean()) :: boolean()
  def shown?(nil, _admin), do: false
  def shown?(%{workflows: workflows, said: said}, admin), do: (admin and workflows != []) or said != nil

  attr :start_on, :any, required: true, doc: "the assign `offer/3` made, or nil"
  attr :admin, :boolean, required: true

  @doc "The form, and what became of the last click."
  def start_on(assigns) do
    ~H"""
    <section :if={shown?(@start_on, @admin)} id="start-on" class="card" style="padding:12px 16px;margin-bottom:14px" aria-label={gettext("Start a workflow")}>
      <form :if={@admin and @start_on.workflows != []} id="start-on-form" phx-submit="start_workflow" style="display:flex;flex-wrap:wrap;gap:8px;align-items:center">
        <label for="start-on-workflow" style="font-size:12px;font-weight:600">{gettext("Start a workflow")}</label>
        <select id="start-on-workflow" name="workflow" style="max-width:100%">
          <option :for={workflow <- @start_on.workflows} value={workflow.id}>{workflow.name}</option>
        </select>
        <Samen.UI.button type="submit" busy_text={gettext("Starting…")}>{gettext("Start")}</Samen.UI.button>
      </form>
      <p id="start-on-said" role={if match?({:error, _}, @start_on.said), do: "alert", else: "status"} style={["font-size:12px;margin:", if(@start_on.said, do: "8px 0 0", else: "0")]}>
        <span :if={@start_on.said}><%= for part <- List.wrap(elem(@start_on.said, 1)) do %>{part}<% end %></span>
        <a :if={@start_on.runs} href={@start_on.runs}>{gettext("Show its runs")}</a>
      </p>
    </section>
    """
  end
end
