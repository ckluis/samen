defmodule Demo.ApiFilterAllowlistTest do
  @moduledoc """
  A resource exposed over JSON:API declares `derive_filter?(false)`: the filter parameters of its routes are an
  explicit choice, not every public attribute. A resource that leaves the default does not compile. Each case compiles a
  throwaway resource carrying the real transformer (`Demo.ScopeFixture.Ext`); the controls compile the same shape with
  the flag declared, and a resource that is not exposed over JSON:API, so the refusal is about the missing declaration.
  """
  use ExUnit.Case, async: false

  defp source(json_api_block, extensions) do
    """
    defmodule Demo.ApiFilterAllowlistFixture.Subject do
      use Ash.Resource,
        domain: nil,
        validate_domain_inclusion?: false,
        data_layer: Ash.DataLayer.Ets,
        authorizers: [Ash.Policy.Authorizer],
        extensions: #{extensions}

      #{json_api_block}

      attributes do
        uuid_primary_key :id
        attribute :name, :string, public?: true
      end

      actions do
        defaults [:read]
      end

      policies do
        policy always() do
          authorize_if always()
        end
      end
    end
    """
  end

  defp compile!(source) do
    purge()
    Code.compile_string(source)
  after
    purge()
  end

  defp purge do
    module = Demo.ApiFilterAllowlistFixture.Subject
    :code.purge(module)
    :code.delete(module)
  end

  @exposed "[Demo.ScopeFixture.Ext, AshJsonApi.Resource]"

  test "a JSON:API resource that leaves derive_filter? on does not compile" do
    json_api = "json_api do\n type \"subject\"\n end"
    err = assert_raise Spark.Error.DslError, fn -> compile!(source(json_api, @exposed)) end
    assert Exception.message(err) =~ "derive_filter?"
  end

  test "a JSON:API resource that sets derive_filter? to true does not compile" do
    json_api = "json_api do\n type \"subject\"\n derive_filter? true\n end"
    assert_raise Spark.Error.DslError, ~r/derive_filter\?/, fn -> compile!(source(json_api, @exposed)) end
  end

  test "CONTROL: the same resource with derive_filter? false compiles" do
    json_api = "json_api do\n type \"subject\"\n derive_filter? false\n end"
    modules = compile!(source(json_api, @exposed))
    assert Enum.any?(modules, fn {module, _} -> module == Demo.ApiFilterAllowlistFixture.Subject end)
  end

  test "CONTROL: a resource that is not exposed over JSON:API needs no declaration" do
    modules = compile!(source("", "[Demo.ScopeFixture.Ext]"))
    assert Enum.any?(modules, fn {module, _} -> module == Demo.ApiFilterAllowlistFixture.Subject end)
  end
end
