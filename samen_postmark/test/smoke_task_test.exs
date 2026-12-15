defmodule SamenPostmark.SmokeTaskTest do
  @moduledoc """
  `mix samen.smoke.postmark` sends through the delivery chokepoint, so a delivery provider the app configures would
  receive the smoke mail instead of the test token: the task refuses to run then, before any request is built. The
  send itself goes over the network and is not run here.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Smoke.Postmark, as: Smoke

  setup do
    prev_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    prev = for k <- [:delivery_provider, :delivery_provider_overrides], do: {k, Application.get_env(:samen_core, k)}
    prev_gate = System.get_env("SAMEN_POSTMARK_SMOKE")
    System.put_env("SAMEN_POSTMARK_SMOKE", "1")

    on_exit(fn ->
      Mix.shell(prev_shell)
      for {k, v} <- prev, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      if prev_gate, do: System.put_env("SAMEN_POSTMARK_SMOKE", prev_gate), else: System.delete_env("SAMEN_POSTMARK_SMOKE")
    end)

    :ok
  end

  # A provider config whose transport would tell the test if a request were built; a refusal never reaches it.
  defp provider_config do
    me = self()
    %{server_token: "t", from: "a@b.test", transport: fn request ->
        send(me, {:transport_called, request})
        {:ok, %{status: 200, body: %{}}}
      end
    }
  end

  defp refused?(config_key, value) do
    Application.put_env(:samen_core, config_key, value)

    assert {:shutdown, 1} = catch_exit(Smoke.run([]))
    assert_received {:mix_shell, :info, [message]}
    assert message =~ "POSTMARK-SMOKE: REFUSED"
    assert message =~ "configures a delivery provider"
    refute_received {:transport_called, _}
  end

  test "an app that sets :delivery_provider is refused before any request" do
    refused?(:delivery_provider, {SamenPostmark.Provider, provider_config()})
  end

  test "an app that sets a per-org override is refused before any request" do
    refused?(:delivery_provider_overrides, %{"org-1" => {SamenPostmark.Provider, provider_config()}})
  end

  test "without the gate variable the task is skipped, whatever the app configures" do
    System.delete_env("SAMEN_POSTMARK_SMOKE")
    Application.put_env(:samen_core, :delivery_provider, {SamenPostmark.Provider, %{}})

    Smoke.run([])
    assert_received {:mix_shell, :info, [message]}
    assert message =~ "SKIPPED"
  end
end
