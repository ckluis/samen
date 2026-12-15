defmodule Samen.Identity.AccountBootTest do
  @moduledoc """
  The account commands start only what they need (`Samen.Identity.AccountBoot`): the repo and the key store, never the
  application's supervision tree, endpoint or job queues (ADR-054; the generated `Release.migrate` pattern).

  A command's real boot is run by the flagship probe (`MIX_ENV=prod mix <app>.account.create`, then a script asserting
  the host application, its endpoint and Oban are not running). Here, the parts a unit can pin: the three generated
  task templates boot through `AccountBoot` and through nothing that starts the application.
  """
  use ExUnit.Case, async: true

  alias Samen.Identity.AccountBoot

  @templates Path.expand("../priv/templates", __DIR__)
  @tasks ~w(account_create_task_ex.eex account_password_task_ex.eex demo_account_task_ex.eex)

  defp code_only(src) do
    src
    |> String.replace(~r/"""(?:.|\n)*?"""/, "")
    |> String.replace(~r/(?m)(?<!#)#(?!\{).*$/, "")
  end

  test "every account task boots through AccountBoot and starts neither the application nor the endpoint" do
    for task <- @tasks do
      src = File.read!(Path.join(@templates, task))
      code = code_only(src)

      assert code =~ "Samen.Identity.AccountBoot.start!(:<%= otp_app %>, <%= module %>.Repo)", "#{task} does not use AccountBoot"
      assert code =~ ~s|Mix.Task.run("app.config")|
      refute code =~ "app.start", "#{task} starts the application"
      refute code =~ "SeedBoot", "#{task} boots through the seed boot (the whole tree)"
      refute code =~ "ensure_all_started(:<%= otp_app %>)", "#{task} starts the application"
      refute code =~ "Endpoint", "#{task} names the endpoint"
    end
  end

  test "control: the detector sees a task that starts the application" do
    for bad <- [~s|Mix.Task.run("app.start")|, "Samen.SeedBoot.start!(:a, AWeb.Endpoint)", "Application.ensure_all_started(:<%= otp_app %>)"] do
      code = code_only(bad)
      assert code =~ "app.start" or code =~ "SeedBoot" or code =~ "ensure_all_started(:<%= otp_app %>)"
    end
  end

  test "AccountBoot starts the kernel and the database drivers, not a host application, and returns :ok on a running repo" do
    assert AccountBoot.applications() == [:samen_core, :ecto_sql, :postgrex, :ash_postgres]
    assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo)
  end
end
