defmodule Samen.Web.MovedSuiteMountTest do
  @moduledoc """
  A router that names the app's former namespace keeps working after the app moved that scope into a suite of the framework
  (ADR-058): the mount, the records domain and a stored object ref mean the suite's resource. A namespace of no suite is
  derived as before.
  """
  use ExUnit.Case, async: false

  alias Samen.Web.{Csv, Mount}
  alias Samen.Web.ObjectRef.Catalog

  defmodule Moved.Primitives.File do
    use Ash.Resource, domain: nil

    attributes do
      uuid_primary_key(:id)
    end
  end

  defmodule Moved.Primitives do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(Samen.Web.MovedSuiteMountTest.Moved.Primitives.File)
    end

    def __samen_suite__, do: %{adopted_from: Some.Host.PrimitivesScope, prefixes: %{file: "sfl"}, defaults: [file: "sfl"]}
  end

  defp list_suite do
    before = Application.get_env(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, [Moved.Primitives])
    on_exit(fn -> if before, do: Application.put_env(:samen_core, :host_domains, before), else: Application.delete_env(:samen_core, :host_domains) end)
  end

  test "resource/2 and the domain of a former namespace are the suite's; the session keeps what the router names" do
    list_suite()
    mount = Mount.new(:files, Some.Host.PrimitivesScope, Some.Host.Repo)

    assert Mount.resource(mount, File) == Moved.Primitives.File
    assert mount.domain == Moved.Primitives
    assert mount.namespace == Some.Host.PrimitivesScope
    assert mount |> Mount.to_session() |> Mount.from_session() |> Mount.resource(File) == Moved.Primitives.File
    assert Csv.resolve_resource(mount, "file") == {:ok, Moved.Primitives.File}

    # another scope of the same app is not the suite's
    assert Mount.resource(Mount.new(:crm, Some.Host.Crm, Some.Host.Repo), File) == Some.Host.Crm.File
  end

  test "an object ref written before the move resolves, and the key of the resource stays what it was" do
    list_suite()
    mount = Mount.new(:crm, Some.Host.Crm, Some.Host.Repo)

    assert Catalog.key_for(Moved.Primitives.File) == "primitives_scope.file"
    assert Catalog.resource_for(mount, "primitives_scope.file") == {:ok, Moved.Primitives.File}
    assert Catalog.resource_for(mount, "primitives.file") == {:ok, Moved.Primitives.File}
    assert Catalog.resource_for(mount, "primitives.person") == {:error, :unknown_key}
    assert Catalog.resource_for(mount, "others.file") == {:error, :unknown_key}
  end

  test "POSITIVE CONTROL: in an app that does not list the suite, every name is derived from the namespace" do
    mount = Mount.new(:files, Some.Host.PrimitivesScope, Some.Host.Repo)

    assert Mount.resource(mount, File) == Some.Host.PrimitivesScope.File
    assert mount.domain == Some.Host.PrimitivesScope
    assert Catalog.key_for(Moved.Primitives.File) == "primitives.file"
    assert Catalog.resource_for(mount, "primitives.file") == {:error, :unknown_key}
    assert Catalog.resource_for(mount, "primitives_scope.file") == {:error, :unknown_key}
  end
end
