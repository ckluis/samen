defmodule Samen.Sequences.Mount do
  @moduledoc """
  The host's Outreach scope as a name a job or a link can carry, as `Samen.Marketing.Mount` is for Marketing: the module that says
  `use Samen.Scopes.Outreach` gives its resources, its repo and the resource of the contacts it writes to (`contact:`, `nil` when the host
  has not named one). A name that is no such domain is an error, so an argument never makes a job read through another module.
  """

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
  def fetch(name) when is_binary(name) do
    fetch(String.to_existing_atom(name))
  rescue
    ArgumentError -> {:error, :unknown_mount}
  end

  def fetch(domain) when is_atom(domain) do
    if Code.ensure_loaded?(domain) and function_exported?(domain, :__outreach__, 0),
      do: {:ok, Map.put(domain.__outreach__(), :domain, domain)},
      else: {:error, :unknown_mount}
  end

  def fetch(_other), do: {:error, :unknown_mount}

  @doc "The mount an Outreach resource belongs to."
  @spec of(module()) :: t()
  def of(resource) do
    {:ok, mount} = resource |> Ash.Resource.Info.domain() |> fetch()
    mount
  end

  @doc "The name of a mount in a job's arguments."
  @spec name(t()) :: String.t()
  def name(%{domain: domain}), do: Atom.to_string(domain)
end
