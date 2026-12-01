# Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter
# keys. Ash refuses such a key (`sortable?: false` / `filterable?: false` on the attribute); these two implementations give
# the refusal its JSON:API shape. They exist only where AshJsonApi is compiled: a host without it has no JSON:API surface.
#
# Both answers are fixed text. A refusal never names the field or the value the caller sent, so one is the same for every
# field and carries nothing a caller could read out of it.
if Code.ensure_loaded?(AshJsonApi.ToJsonApiError) do
  defimpl AshJsonApi.ToJsonApiError, for: Ash.Error.Query.UnsortableField do
    @moduledoc false
    def to_json_api_error(_error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 400,
        code: "invalid_sort",
        title: "InvalidSort",
        detail: "Invalid sort parameter: this field cannot be used to sort.",
        source_parameter: "sort",
        meta: %{}
      }
    end
  end

  defimpl AshJsonApi.ToJsonApiError, for: Ash.Error.Query.InvalidFilterReference do
    @moduledoc false
    def to_json_api_error(_error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 400,
        code: "invalid_filter",
        title: "InvalidFilter",
        detail: "Invalid filter parameter: this field cannot be used to filter.",
        source_parameter: "filter",
        meta: %{}
      }
    end
  end
end
