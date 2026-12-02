defmodule Samen.Api.QueryErrors do
  @moduledoc """
  The JSON:API shape of the three refusals of a list: a field that is not a sort key (`Ash.Error.Query.UnsortableField`,
  a 400 `invalid_sort`), a field that is not a filter key (`Ash.Error.Query.InvalidFilterReference`, a 400
  `invalid_filter`) and a page whose pagination cursors cannot be shown to hold only values stored in clear
  (`Samen.Api.PageRefused`, a 400 `page_refused`).

  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter
  keys. Each answer is fixed text: it names neither the field nor the value the caller sent.

  The shapes are `AshJsonApi.ToJsonApiError` implementations, ordinary source below, compiled when AshJsonApi is: `samen_core`
  lists `ash_json_api` as an optional dependency, which Mix compiles before it in a host that has it, so the implementations
  are consolidated with the host's protocols. A host without AshJsonApi has no JSON:API surface and no implementations.
  `defined?/0` asks AshJsonApi's own dispatch, and `mix samen.verify.api_contract` fails for a JSON:API host where it is false.
  """

  @protocol AshJsonApi.ToJsonApiError

  # {error module, code, title, detail, source parameter}
  @shapes [
    {Ash.Error.Query.UnsortableField, "invalid_sort", "InvalidSort", "Invalid sort parameter: this field cannot be used to sort.", "sort"},
    {Ash.Error.Query.InvalidFilterReference, "invalid_filter", "InvalidFilter", "Invalid filter parameter: this field cannot be used to filter.", "filter"},
    {Samen.Api.PageRefused, "page_refused", "PageRefused", "This page cannot be served: its pagination cursors may hold only values stored in clear.", nil}
  ]

  @doc "The error modules this module gives a JSON:API shape."
  @spec error_modules() :: [module()]
  def error_modules, do: Enum.map(@shapes, &elem(&1, 0))

  @doc """
  The `{code, title, detail, source parameter}` of the answer for `error_module`, or `nil` for a module with no shape here.
  """
  @spec shape(module()) :: {String.t(), String.t(), String.t(), String.t() | nil} | nil
  def shape(error_module) do
    case List.keyfind(@shapes, error_module, 0) do
      {_module, code, title, detail, parameter} -> {code, title, detail, parameter}
      nil -> nil
    end
  end

  @doc """
  True when AshJsonApi's own dispatch (`AshJsonApi.ToJsonApiError.impl_for/1`) resolves each of the three errors to the
  implementation defined here and that implementation answers with the shape above. False when AshJsonApi is not compiled
  (the question is asked of a JSON:API host) or when one error dispatches elsewhere or nowhere.
  """
  @spec defined?(module()) :: boolean()
  def defined?(protocol \\ @protocol) do
    Code.ensure_loaded?(protocol) and Enum.all?(@shapes, &dispatches_to_shape?(protocol, &1))
  end

  defp dispatches_to_shape?(protocol, {error_module, code, _title, detail, parameter}) do
    expected = Module.concat(protocol, error_module)
    error = struct(error_module)

    protocol.impl_for(error) == expected and
      match?(
        %{status_code: 400, code: ^code, detail: ^detail, source_parameter: ^parameter},
        protocol.to_json_api_error(error)
      )
  end

  if Code.ensure_loaded?(AshJsonApi.ToJsonApiError) do
    defimpl AshJsonApi.ToJsonApiError, for: Ash.Error.Query.UnsortableField do
      @moduledoc false
      def to_json_api_error(_error) do
        {code, title, detail, parameter} = Samen.Api.QueryErrors.shape(Ash.Error.Query.UnsortableField)
        Samen.Api.QueryErrors.answer(code, title, detail, parameter)
      end
    end

    defimpl AshJsonApi.ToJsonApiError, for: Ash.Error.Query.InvalidFilterReference do
      @moduledoc false
      def to_json_api_error(_error) do
        {code, title, detail, parameter} = Samen.Api.QueryErrors.shape(Ash.Error.Query.InvalidFilterReference)
        Samen.Api.QueryErrors.answer(code, title, detail, parameter)
      end
    end

    defimpl AshJsonApi.ToJsonApiError, for: Samen.Api.PageRefused do
      @moduledoc false
      def to_json_api_error(_error) do
        {code, title, detail, parameter} = Samen.Api.QueryErrors.shape(Samen.Api.PageRefused)
        Samen.Api.QueryErrors.answer(code, title, detail, parameter)
      end
    end

    @doc false
    def answer(code, title, detail, parameter) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 400,
        code: code,
        title: title,
        detail: detail,
        source_parameter: parameter,
        meta: %{}
      }
    end
  end
end
