defmodule Samen.Web.Settings.LanguageForms do
  @moduledoc false
  # The choice of a language and of a time zone on the profile page: the person's own, and for an admin the default of the organization. The
  # language is not shown when the app offers one. Nothing is shown on the operator plane, where a page is in the operator's own.
  #
  # Each is a plain form that posts to `Samen.Web.Settings.LanguageController`: the answer is a new page, because an open one keeps the texts and
  # times it has.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.Web.Settings.Live, only: [operator_plane?: 1]

  alias Samen.{Languages, TimeZones}
  alias Samen.Web.Mount
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor

  attr(:mount, :any, required: true)
  attr(:org_id, :string, required: true)
  attr(:user, :any, required: true, doc: "the person's `User`, with `language` and `time_zone`")
  attr(:scope, :any, required: true, doc: "the scope the page acts with")
  attr(:org_defaults, :any, default: nil, doc: "`of_organization/3`")
  attr(:notices, :map, default: %{}, doc: "what the controller did, by `:language` and `:time_zone`")

  def language_forms(assigns) do
    ~H"""
    <%= if not operator_plane?(@mount) do %>
      <.card
        :if={Languages.choice?()}
        field={:language}
        title={gettext("Language")}
        own={gettext("Language of your pages and emails")}
        own_none={gettext("The workspace's language")}
        default={gettext("Default language of this workspace")}
        default_none={gettext("The app's language (%{language})", language: Languages.name(Languages.default()))}
        failed={gettext("The default language of this workspace could not be read right now. Reload the page.")}
        options={for language <- Languages.offered(), do: {language, Languages.name(language), Languages.tag(language)}}
        {Map.take(assigns, [:mount, :org_id, :user, :scope, :org_defaults, :notices])}
      />
      <.card
        field={:time_zone}
        title={gettext("Time zone")}
        own={gettext("Time zone of your pages and emails")}
        own_none={gettext("The workspace's time zone")}
        default={gettext("Default time zone of this workspace")}
        default_none={gettext("The app's time zone (%{time_zone})", time_zone: TimeZones.label(TimeZones.default()))}
        failed={gettext("The default time zone of this workspace could not be read right now. Reload the page.")}
        options={for zone <- TimeZones.names(), do: {zone, TimeZones.label(zone), nil}}
        {Map.take(assigns, [:mount, :org_id, :user, :scope, :org_defaults, :notices])}
      />
    <% end %>
    """
  end

  defp card(assigns) do
    assigns = assign(assigns, id: id(assigns.field), action: path(assigns.mount, assigns.field), notice: message(assigns.field, assigns.notices[assigns.field]))

    ~H"""
    <div id={"settings-#{@id}"} class="card" style="padding:18px 20px;margin-top:20px">
      <h3 style="margin:0 0 8px">{@title}</h3>
      <p :if={@notice} id={"settings-#{@id}-notice"} role="status" style="margin:8px 0">{@notice}</p>
      <.choice field={@field} of="person" action={@action} org_id={@org_id} label={@own} none={@own_none} options={@options} chosen={Map.get(@user, @field)} />
      <.choice
        :if={match?({:ok, _}, @org_defaults) and TenantActor.administrable?(@mount, @scope)}
        field={@field}
        of="organization"
        action={@action <> "/organization"}
        org_id={@org_id}
        label={@default}
        none={@default_none}
        options={@options}
        chosen={elem(@org_defaults, 1)[@field]}
      />
      <p :if={@org_defaults == {:error, :unavailable}} id={"settings-#{@id}-unavailable"} role="alert" style="margin:10px 0 0">{@failed}</p>
    </div>
    """
  end

  defp choice(assigns) do
    assigns = assign(assigns, id: id(assigns.field), known?: List.keymember?(assigns.options, assigns.chosen, 0))

    ~H"""
    <form id={"#{@id}-form-#{@of}"} method="post" action={@action} style="margin-top:10px">
      <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(@action)} />
      <input type="hidden" name="org" value={@org_id} />
      <div class="field">
        <label for={"#{@id}-#{@of}"}>{@label}</label>
        <select id={"#{@id}-#{@of}"} name={@field}>
          <option value="" selected={not @known? and not kept?(@field, @chosen)}>{@none}</option>
          <option :if={not @known? and kept?(@field, @chosen)} value={@chosen} selected>{@chosen}</option>
          <option :for={{value, name, lang} <- @options} value={value} lang={lang} selected={value == @chosen}>{name}</option>
        </select>
      </div>
      <button type="submit" class="btn" id={"#{@id}-save-#{@of}"}>{gettext("Save")}</button>
    </form>
    """
  end

  # An older name of a zone is not in the list, and counts.
  defp kept?(:time_zone, chosen), do: TimeZones.known?(chosen)
  defp kept?(:language, _chosen), do: false

  defp id(:language), do: "language"
  defp id(:time_zone), do: "time-zone"

  @doc "The words for a code of `Samen.Web.Settings.LanguageController` about `field`; `nil` for anything else."
  @spec message(:language | :time_zone, term()) :: String.t() | nil
  def message(:language, "saved"), do: gettext("The language was saved.")
  def message(:language, "refused"), do: gettext("The language was not saved: you cannot change it, or the app does not offer it.")
  def message(:language, "operator_plane"), do: gettext("A language is chosen by the person it is for, on their own profile.")
  def message(:language, "unavailable"), do: gettext("The language could not be saved right now. Try again.")
  def message(:time_zone, "saved"), do: gettext("The time zone was saved.")
  def message(:time_zone, "refused"), do: gettext("The time zone was not saved: you cannot change it, or there is no such time zone.")
  def message(:time_zone, "operator_plane"), do: gettext("A time zone is chosen by the person it is for, on their own profile.")
  def message(:time_zone, "unavailable"), do: gettext("The time zone could not be saved right now. Try again.")
  def message(_field, _code), do: nil

  @doc "Where the person's form posts to; the organization's is `/organization` under it."
  @spec path(Mount.t(), :language | :time_zone) :: String.t()
  def path(mount, field), do: Mount.label(mount, :settings_path, "/settings") <> "/" <> id(field)

  @doc "What the organization has as its defaults, for the page to show."
  @spec of_organization(Mount.t(), Samen.Scope.t(), String.t()) :: {:ok, %{language: Languages.language() | nil, time_zone: TimeZones.zone() | nil}} | {:error, :unavailable}
  def of_organization(mount, scope, org_id), do: Guard.run(:settings_org_language, scope, fn -> mount |> org!(scope, org_id) |> Map.take([:language, :time_zone]) end)

  @doc false
  def org!(mount, scope, org_id) do
    require Ash.Query
    Mount.resource(mount, Org) |> Ash.Query.filter(id == ^org_id) |> Ash.Query.limit(1) |> Ash.read_one!(scope: scope)
  end
end
