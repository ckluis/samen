defmodule Samen.Transformers.ApiKeyScopePolicy do
  @moduledoc """
  Enforces an API key's declared scopes on every resource exposed over JSON:API, by construction.

  For a resource that carries the `AshJsonApi.Resource` extension this prepends, ahead of every policy the
  resource declares:

      policy Samen.Policy.ApiKeyScopeRefused do
        forbid_if always()
      end

  The condition is true only for a key request whose scopes do not permit the action, so for that request the
  policy forbids, and for every other request (a person, a system actor, `nil`, a key whose scopes cover the
  action) it does not apply. It never authorizes: whether an action is allowed is decided by the policies the
  resource declares alone, an action none of them covers stays forbidden, and a key can do what BOTH its scopes and
  those policies allow. It is the first policy, so a `bypass` the resource declares after it cannot skip it. A
  resource not exposed over JSON:API is untouched.

  It also adds `Samen.Api.CursorGuard` to such a resource, as a read preparation: a page whose pagination cursor would
  carry a vault-routed value is refused.

  The resource must use `Ash.Policy.Authorizer`: an exposed resource without one would serve a key's request
  with no policy at all, so compilation raises instead.

  The resource declares its `show_fields` (AshJsonApi serves every public field of a resource that does not), and they may not
  name the `custom` field bag (organization-defined values, some declared as personal data).

  The resource must also declare `derive_filter?(false)` in its `json_api` block: lists filter by fields stored in
  clear, and the filter parameters of its routes are then an explicit choice instead of every public attribute.
  """
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @json_api Module.concat(["AshJsonApi", "Resource"])

  @impl true
  def before?(_), do: false

  @impl true
  def transform(dsl_state) do
    extensions = Transformer.get_persisted(dsl_state, :spark_extensions, [])

    if @json_api in extensions do
      unless Ash.Policy.Authorizer in extensions do
        raise Spark.Error.DslError,
          module: Transformer.get_persisted(dsl_state, :module),
          path: [:policies],
          message:
            "a resource exposed over JSON:API must use `authorizers: [Ash.Policy.Authorizer]`: " <>
              "an API key's scopes are enforced by a policy, and a resource with no policies would serve its requests unchecked"
      end

      check_derive_filter!(dsl_state)
      check_show_fields!(dsl_state)
      check_family!(dsl_state)

      always = Ash.Policy.Check.Builtins.always()

      {:ok, forbid} =
        Transformer.build_entity(Ash.Policy.Authorizer, [:policies, :policy], :forbid_if, check: always)

      {:ok, policy} =
        Transformer.build_entity(Ash.Policy.Authorizer, [:policies], :policy,
          condition: {Samen.Policy.ApiKeyScopeRefused, []},
          description: "an API key's declared scopes do not permit this action",
          policies: [forbid]
        )

      {:ok, guard} = Ash.Resource.Builder.build_preparation(Samen.Api.CursorGuard)

      dsl_state =
        dsl_state
        |> Transformer.add_entity([:policies], policy)
        |> Transformer.add_entity([:preparations], guard)

      {:ok, dsl_state}
    else
      {:ok, dsl_state}
    end
  end

  # The filter parameters of a JSON:API route are derived from the resource's public attributes unless the resource turns
  # that off, so a resource states its choice: a derived filter is never the default.
  defp check_derive_filter!(dsl_state) do
    if Transformer.get_option(dsl_state, [:json_api], :derive_filter?, true) != false do
      raise Spark.Error.DslError,
        module: Transformer.get_persisted(dsl_state, :module),
        path: [:json_api, :derive_filter?],
        message:
          "a resource exposed over JSON:API must declare `derive_filter?(false)` in its `json_api` block: lists " <>
            "filter by fields stored in clear, and the filter parameters of its routes are an explicit choice, " <>
            "not every public attribute"
    end
  end

  # A resource exposed over JSON:API declares its `show_fields`: AshJsonApi serves every public field of a resource that does
  # not (the `custom` field bag, a public attribute, included), so the allowlist is a declaration, never a default. Lists sort
  # and filter by fields stored in clear, and the `custom` bag holds organization-defined values, some declared as personal
  # data: the bag is not a `show_fields` entry, so it is neither served by the API nor a sort key there.
  defp check_show_fields!(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)

    case Transformer.get_option(dsl_state, [:json_api], :show_fields, nil) do
      nil ->
        raise Spark.Error.DslError,
          module: module,
          path: [:json_api, :show_fields],
          message:
            "a resource exposed over JSON:API must declare its `show_fields` in its `json_api` block: the allowlist of fields it " <>
              "serves is a declaration, not every public field"

      fields ->
        if :custom in List.wrap(fields) do
          raise Spark.Error.DslError,
            module: module,
            path: [:json_api, :show_fields],
            message:
              "the `custom` field bag is not a `show_fields` entry of a resource exposed over JSON:API: lists sort and filter by " <>
                "fields stored in clear, and the bag holds organization-defined values, some declared as personal data"
        end
    end
  end

  # A scope `family.type` is read by splitting on the dot, so a family that contains one would be taken for a
  # family and a type: a domain's `samen_api_family/0` may not return one.
  defp check_family!(dsl_state) do
    domain = Transformer.get_persisted(dsl_state, :domain)

    if is_atom(domain) and not is_nil(domain) and Code.ensure_compiled(domain) == {:module, domain} and
         function_exported?(domain, :samen_api_family, 0) do
      family = to_string(domain.samen_api_family())

      if String.contains?(family, ".") do
        raise Spark.Error.DslError,
          module: Transformer.get_persisted(dsl_state, :module),
          path: [:json_api],
          message:
            "the API scope family #{inspect(family)} of #{inspect(domain)} (its `samen_api_family/0`) contains a dot: " <>
              "a scope `family.type` is split on the dot, so a family may not contain one"
      end
    end
  end
end
