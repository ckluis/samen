defmodule Samen.Marketing.Mount do
  @moduledoc """
  The host's Marketing scope as a name a job can carry (ADR-014 §7).

  A job cannot carry modules or a repo. It carries the name of the domain that says `use Samen.Scopes.Marketing`, and
  `fetch/1` turns the name back into the resources and the repo. A name that is no such domain is an error, so an argument
  never makes the job read through a module of somebody else's choice.
  """

  @type t :: %{
          domain: module(),
          repo: module(),
          campaign: module(),
          segment: module(),
          subscriber: module(),
          template: module(),
          send: module(),
          suppression: module(),
          consent_event: module()
        }

  @doc "The mount of `domain`, a module or the name `name/1` made of it."
  @spec fetch(module() | String.t() | nil) :: {:ok, t()} | {:error, :unknown_mount}
  def fetch(name) when is_binary(name) do
    fetch(String.to_existing_atom(name))
  rescue
    ArgumentError -> {:error, :unknown_mount}
  end

  def fetch(domain) when is_atom(domain) do
    if Code.ensure_loaded?(domain) and function_exported?(domain, :__marketing__, 0),
      do: {:ok, Map.put(domain.__marketing__(), :domain, domain)},
      else: {:error, :unknown_mount}
  end

  def fetch(_other), do: {:error, :unknown_mount}

  @doc "The mount a Marketing resource belongs to."
  @spec of(module()) :: t()
  def of(resource) do
    {:ok, mount} = resource |> Ash.Resource.Info.domain() |> fetch()
    mount
  end

  @doc "The name of a mount in a job's arguments."
  @spec name(t()) :: String.t()
  def name(%{domain: domain}), do: Atom.to_string(domain)
end
