defmodule Samen.Api.QueryErrors do
  @moduledoc """
  The JSON:API shape of the three refusals of a list: a field that is not a sort key (`Ash.Error.Query.UnsortableField`,
  a 400 `invalid_sort`), a field that is not a filter key (`Ash.Error.Query.InvalidFilterReference`, a 400
  `invalid_filter`) and a page whose pagination cursors cannot be shown to hold only values stored in clear
  (`Samen.Api.PageRefused`, a 400 `page_refused`).

  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter
  keys. Each answer is fixed text: it names neither the field nor the value the caller sent.

  The shapes are `AshJsonApi.ToJsonApiError` implementations, so they exist only in a host that compiles AshJsonApi.
  `define/0` defines them, once, and `Samen.Api.Help.ErrorHints` calls it when the host's API endpoint compiles
  (`plug(Samen.Api.Help.ErrorHints, router: ...)`, the line every JSON:API host already carries), where AshJsonApi is
  certainly present: `samen_core` has no dependency on it, and no compile order between the two decides the outcome.
  `mix samen.verify.api_contract` fails for a host whose answers are not these (`defined?/0`).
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
  Defines the shapes that are not defined yet. A no-op when AshJsonApi is not compiled. Returns `:ok`.
  """
  @spec define() :: :ok
  def define do
    if Code.ensure_loaded?(@protocol) do
      for shape <- @shapes, not impl_loaded?(elem(shape, 0)) do
        Code.eval_quoted(impl_ast(shape))
      end
    end

    :ok
  end

  @doc """
  True when AshJsonApi answers each of the three errors with the shape defined here, false when one has no implementation
  or another one. False too when AshJsonApi is not compiled: the question is asked of a JSON:API host.
  """
  @spec defined?() :: boolean()
  def defined? do
    Code.ensure_loaded?(@protocol) and Enum.all?(@shapes, &answers_with_shape?/1)
  end

  defp impl_module(error_module), do: Module.concat(@protocol, error_module)

  defp impl_loaded?(error_module), do: Code.ensure_loaded?(impl_module(error_module))

  defp answers_with_shape?({error_module, code, _title, detail, parameter}) do
    impl = impl_module(error_module)

    Code.ensure_loaded?(impl) and
      match?(
        %{status_code: 400, code: ^code, detail: ^detail, source_parameter: ^parameter},
        impl.to_json_api_error(struct(error_module))
      )
  end

  defp impl_ast({error_module, code, title, detail, parameter}) do
    quote do
      defimpl unquote(@protocol), for: unquote(error_module) do
        @moduledoc false
        def to_json_api_error(_error) do
          %AshJsonApi.Error{
            id: Ash.UUID.generate(),
            status_code: 400,
            code: unquote(code),
            title: unquote(title),
            detail: unquote(detail),
            source_parameter: unquote(parameter),
            meta: %{}
          }
        end
      end
    end
  end
end
