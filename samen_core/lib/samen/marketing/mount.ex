defmodule Samen.Marketing.Mount do
  @moduledoc false
  # The host's Marketing scope as a name a job can carry (ADR-014 §7).
  #
  # A job cannot carry modules or a repo. It carries the name of the domain that says `use Samen.Scopes.Marketing`, and
  # `fetch/1` turns the name back into the resources and the repo. A name that is no such domain is an error, so an argument
  # never makes the job read through a module of somebody else's choice.

  alias Samen.Suite.Names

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
  def fetch(name) do
    case Names.mounted(name, :__marketing__) do
      {:ok, domain} -> {:ok, Map.put(domain.__marketing__(), :domain, domain)}
      :error -> {:error, :unknown_mount}
    end
  end

  @doc "The mount a Marketing resource belongs to."
  @spec of(module()) :: t()
  def of(resource) do
    {:ok, mount} = resource |> Ash.Resource.Info.domain() |> fetch()
    mount
  end

  @doc "The name of a mount in a job's arguments. A scope that moved into a suite keeps its former name there (`Samen.Suite.Names.stored/1`)."
  @spec name(t()) :: String.t()
  def name(%{domain: domain}), do: domain |> Names.stored() |> Atom.to_string()
end
