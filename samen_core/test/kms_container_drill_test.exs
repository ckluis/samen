defmodule Samen.KmsContainerDrillTest do
  @moduledoc """
  The container drill of the key store (`scripts/kms_container_drill.sh`), as far as it can be proven without a container
  runtime: the two documents give the same commands, the images are pinned, and the drill catches every planted defect. The
  drill itself runs the commands on Linux, as the CI step `kms_container_drill`.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @guide Path.join(@root, "docs/upgrade/from-v0.1.0.md")
  @templates Path.join(@root, "samen_core/priv/templates")
  @drill Path.join(@root, "scripts/kms_container_drill.py")
  @blocks ~w(prepare create copy-in check start export new-release accounts bind)

  defp blocks(text) do
    for [_, name, body] <-
          Regex.scan(
            ~r/^<!-- drill:kms-container:([a-z-]+) begin -->\n(.*?)^<!-- drill:kms-container:\1 end -->$/ms,
            text
          ),
        into: %{},
        do: {name, body |> String.split("\n", trim: true) |> Enum.map(&String.trim_leading/1)}
  end

  @app "widgetco"
  @module "Widgetco"
  @port "4050"

  # a template as a generated app has it (test/templates_parity_test.exs pins the rendered files)
  defp rendered(template) do
    File.read!(Path.join(@templates, template))
    |> String.replace("<%= otp_app %>", @app)
    |> String.replace("<%= module %>", @module)
    |> String.replace("<%= http_port %>", @port)
  end

  test "the upgrade guide and the generated deploy runbook give the same key store commands" do
    runbook = blocks(rendered("deploy_runbook.eex"))

    guide =
      for {name, lines} <- blocks(File.read!(@guide)), into: %{} do
        {name,
         Enum.map(
           lines,
           &(&1
             |> String.replace("<app>", @app)
             |> String.replace("<App>", @module)
             |> String.replace("<port>", @port))
         )}
      end

    assert Enum.sort(Map.keys(guide)) == Enum.sort(@blocks)
    assert guide == runbook
  end

  test "the documented create runs as the app's user and the copy-in sets the owner after the copy" do
    blocks = blocks(File.read!(@guide))
    assert [create] = blocks["create"]
    refute create =~ "--user"
    assert create =~ "--env-file"

    copied = Enum.find_index(blocks["copy-in"], &(&1 =~ " cp -a "))
    owned = Enum.find_index(blocks["copy-in"], &(&1 =~ " chown -R 65534 <key_dir>"))
    assert is_integer(copied) and is_integer(owned) and copied < owned
  end

  test "every image is pinned by digest and the builder has the toolchain of .tool-versions" do
    dockerfile = rendered("dockerfile.eex")

    images =
      Regex.scan(~r/^ARG \w+_IMAGE="([^"]+)"$/m, dockerfile, capture: :all_but_first)
      |> List.flatten()

    drill =
      Regex.scan(~r/^(?:POSTGRES|BUILDKIT) = "([^"]+)"$/m, File.read!(@drill),
        capture: :all_but_first
      )
      |> List.flatten()

    assert length(images) == 2 and length(drill) == 2

    for image <- images ++ drill,
        do:
          assert(
            image =~ ~r/\A[^@\s]+:[^@\s]+@sha256:[0-9a-f]{64}\z/,
            "not pinned by digest: #{image}"
          )

    # every stage starts from one of the pinned images or from an earlier stage
    froms = Regex.scan(~r/^FROM (\S+)/m, dockerfile, capture: :all_but_first) |> List.flatten()
    assert froms == ["${BUILDER_IMAGE}", "deps", "${RUNNER_IMAGE}"]

    tools = File.read!(Path.join(@root, ".tool-versions"))
    [_, erlang] = Regex.run(~r/^erlang (\S+)$/m, tools)
    [_, elixir] = Regex.run(~r/^elixir ([0-9.]+)/m, tools)
    assert hd(images) =~ "hexpm/elixir:#{elixir}-erlang-#{erlang}-debian-"
  end

  test "the drill passes on the documented commands and catches every planted defect" do
    {out, code} =
      System.cmd("python3", [Path.join(@root, "scripts/kms_container_drill_test.py")],
        stderr_to_stdout: true
      )

    assert code == 0, out
    assert out =~ "KMS DRILL SELF-TEST: ALL PASSED"
    assert length(Regex.scan(~r/^ok   caught: /m, out)) >= 24
  end
end
