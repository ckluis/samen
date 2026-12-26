defmodule Samen.Sequences.Mount do
  @moduledoc false
  # The host's Outreach scope as a name a job or a link can carry, as `Samen.Marketing.Mount` is for Marketing: the module that says
  # `use Samen.Scopes.Outreach` gives its resources, its repo and the resource of the contacts it writes to (`contact:`, `nil` when the host
  # has not named one). A name that is no such domain is an error, so an argument never makes a job read through another module.

  alias Samen.Suite.Names

  @type t :: %{
          domain: module(),
          repo: module(),
          sequence: module(),
          enrollment: module(),
          step_send: module(),
          contact: module() | nil
        }

  @doc "The mount of `domain`, a module or the name `name/1` made of it."
  @spec fetch(module() | String.t() | nil) :: {:ok, t()} | {:error, :unknown_mount}
  def fetch(name) do
    case Names.mounted(name, :__outreach__) do
      {:ok, domain} -> {:ok, domain.__outreach__() |> Map.put(:domain, domain) |> Map.update!(:contact, &(&1 && Names.current(&1)))}
      :error -> {:error, :unknown_mount}
    end
  end

  @doc "The mount an Outreach resource belongs to."
  @spec of(module()) :: t()
  def of(resource) do
    {:ok, mount} = resource |> Ash.Resource.Info.domain() |> fetch()
    mount
  end

  @doc "The name of a mount in a job's arguments. A scope that moved into a suite keeps its former name there (`Samen.Suite.Names.stored/1`)."
  @spec name(t()) :: String.t()
  def name(%{domain: domain}), do: domain |> Names.stored() |> Atom.to_string()
end
