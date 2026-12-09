defmodule Samen.Delivery.ProdGuardTest do
  @moduledoc """
  A production build refuses to start when `Samen.Delivery.LocalSink` is a delivery adapter of any send path or
  when the development mailbox is enabled; a development or test build never raises, and a production build with
  neither starts. The env reader is the guard's test seam (`&Mix.env/0` by default).
  """
  use ExUnit.Case, async: false

  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Delivery.ProdGuard

  defmodule RealAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_), do: true
    @impl true
    def deliver(_message, _config), do: {:ok, %{}}
  end

  @keys [
    {:samen_core, EmailWorker},
    {:samen_core, Samen.Scopes.Marketing.SendWorker},
    {:samen_core, :delivery_provider},
    {:samen_core, :delivery_provider_overrides},
    {:samen_core, :delivery_env},
    {:samen_web, :dev_mailbox}
  ]

  setup do
    saved = for {app, key} <- @keys, do: {app, key, Application.fetch_env(app, key)}
    for {app, key} <- @keys, do: Application.delete_env(app, key)

    on_exit(fn ->
      for {app, key, saved} <- saved do
        case saved do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    :ok
  end

  defp prod, do: fn -> :prod end

  test "a production build with a real adapter and no mailbox flag starts" do
    Application.put_env(:samen_core, :delivery_provider, {RealAdapter, %{}})
    assert ProdGuard.assert_prod_ready!(prod()) == :ok
  end

  test "a production build with nothing configured starts (the chokepoint blocks sends honestly)" do
    assert ProdGuard.assert_prod_ready!(prod()) == :ok
  end

  for {label, setup} <- [
        {"the lifecycle worker's adapter", {:samen_core, EmailWorker, [adapter: LocalSink]}},
        {"the marketing worker's adapter", {:samen_core, Samen.Scopes.Marketing.SendWorker, [adapter: LocalSink]}},
        {"the host default provider", {:samen_core, :delivery_provider, {LocalSink, %{}}}},
        {"a per-org override", {:samen_core, :delivery_provider_overrides, %{"org-1" => {LocalSink, %{}}}}}
      ] do
    test "a production build refuses to start with the sink as #{label}" do
      {app, key, value} = unquote(Macro.escape(setup))
      Application.put_env(app, key, value)

      error = assert_raise RuntimeError, fn -> ProdGuard.assert_prod_ready!(prod()) end
      assert error.message =~ "a production setting routes mail to Samen.Delivery.LocalSink"
      assert error.message =~ "delivery adapter other than the local sink must be named"
      # it says which setting it found, and prints no config recipe and no pointer to a guide
      assert error.message =~ inspect(key)
      refute error.message =~ "byo-esp"
      refute error.message =~ ~r/config :samen_core/
    end
  end

  test "a production build refuses to start when :delivery_env is :test" do
    Application.put_env(:samen_core, :delivery_env, :test)

    error = assert_raise RuntimeError, fn -> ProdGuard.assert_prod_ready!(prod()) end
    assert error.message =~ "a production setting routes mail to Samen.Delivery.LocalSink"
    assert error.message =~ ":delivery_env is :test"
  end

  test "a production build refuses to start with the development mailbox enabled" do
    Application.put_env(:samen_web, :dev_mailbox, true)

    error = assert_raise RuntimeError, fn -> ProdGuard.assert_prod_ready!(prod()) end
    assert error.message =~ "development mailbox is enabled in production"
    assert error.message =~ "config :samen_web, dev_mailbox"
  end

  test "development and test never raise, even with the sink and the mailbox" do
    Application.put_env(:samen_core, EmailWorker, adapter: LocalSink)
    Application.put_env(:samen_web, :dev_mailbox, true)

    assert ProdGuard.assert_prod_ready!(fn -> :dev end) == :ok
    assert ProdGuard.assert_prod_ready!(fn -> :test end) == :ok
  end

  test "the sink is detected only when it is the adapter, not for another adapter" do
    Application.put_env(:samen_core, EmailWorker, adapter: RealAdapter)
    refute ProdGuard.sink_configured?()

    Application.put_env(:samen_core, EmailWorker, adapter: LocalSink)
    assert ProdGuard.sink_configured?()
  end

  test "the demo host and the generated application templates call the guard from start/2" do
    root = Path.expand("../../..", __DIR__)

    sources = [
      Path.join(root, "demo/lib/demo/application.ex"),
      Path.join(root, "driftwood/lib/driftwood/application.ex"),
      Path.join(root, "pawchart/lib/pawchart/application.ex"),
      Path.join(root, "samen_core/priv/templates/application_ex.eex"),
      Path.join(root, "samen_core/priv/templates/application_ex_web.eex")
    ]

    for path <- sources do
      # a call on its own line, not in a comment
      calls =
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.count(&(String.trim(&1) == "Samen.Delivery.ProdGuard.assert_prod_ready!()"))

      assert calls == 1, "#{Path.basename(path)} must call Samen.Delivery.ProdGuard.assert_prod_ready!() once"
    end
  end
end
