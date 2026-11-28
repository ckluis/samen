defmodule Samen.AI.Mcp.Parity do
  @moduledoc """
  The parity report of one caller over one router: for every read route of the tool vocabulary, the four answers
  that must agree.

    * `listed?`: is the tool in `Samen.AI.Mcp.Tools.list/3`;
    * `help?`: does `Samen.Api.Help.resource/4` list the route (matched by route type and path);
    * `request`: what a real JSON:API request answered, `:refused` or `:allowed`;
    * `call`: what the tool call answered, `:refused` or `:allowed`.

  `call_fun` is the test's driver: `call_fun.(:request | :call, spec)` returns `:refused` or `:allowed`. A refusal is
  what the JSON:API answers with 403 and what the tool answers with `forbidden` or `key_has_no_scopes`; a request for
  a record that does not exist is not a refusal. The guarantee is `listed? == help? == (request == :allowed) ==
  (call == :allowed)`, and `mismatches/1` returns the rows where it does not hold.
  """

  alias Samen.AI.Mcp.Tools
  alias Samen.Api.Help

  @type row :: %{
          tool: String.t(),
          type: String.t(),
          route: atom(),
          listed?: boolean(),
          help?: boolean(),
          request: :allowed | :refused,
          call: :allowed | :refused
        }

  @doc "One row per tool of the vocabulary of `router`, for `actor`."
  @spec report(module(), term(), (:request | :call, Tools.spec() -> :allowed | :refused), keyword()) :: [row()]
  def report(router, actor, call_fun, opts \\ []) do
    {:ok, vocabulary} = Tools.vocabulary(router)
    {:ok, listed} = Tools.list(actor, router)
    listed_names = MapSet.new(listed, & &1["name"])
    prefix = Keyword.get(opts, :prefix, "/api/v1")

    for spec <- vocabulary do
      %{
        tool: spec.name,
        type: spec.type,
        route: spec.route.type,
        listed?: MapSet.member?(listed_names, spec.name),
        help?: help_lists?(actor, router, spec, prefix),
        request: call_fun.(:request, spec),
        call: call_fun.(:call, spec)
      }
    end
  end

  @doc "The rows where the four answers disagree."
  @spec mismatches([row()]) :: [row()]
  def mismatches(rows) do
    Enum.reject(rows, fn row ->
      allowed? = row.request == :allowed
      row.listed? == row.help? and row.help? == allowed? and allowed? == (row.call == :allowed)
    end)
  end

  defp help_lists?(actor, router, spec, prefix) do
    case Help.resource(actor, router, spec.type, prefix: prefix) do
      {:ok, detail} ->
        Enum.any?(detail["actions"], &(&1["route"] == to_string(spec.route.type) and &1["path"] == prefix <> spec.route.route))

      :not_found ->
        false
    end
  end
end
