defmodule Samen.Delivery.AuthMailerBoundTest do
  @moduledoc """
  `Samen.Delivery.AuthMailer.dispatch_later/3` sends in children of `Samen.Delivery.TaskSupervisor`, which holds at most
  `AuthMailer.max_mail_tasks/0` sends. A send past the bound is dropped and reported once, by its tag, and the caller
  still gets `{:ok, :queued}`; so does a caller when the supervisor is not running.
  """
  use ExUnit.Case, async: false

  alias Samen.Delivery.AuthMailer

  defmodule Holding do
    @moduledoc false
    use Samen.Delivery.Provider
    @impl true
    def configured?(config), do: is_pid(Map.get(config, :notify))
    @impl true
    def deliver(message, config) do
      send(config.notify, {:held, self(), message.to_subscriber_id})

      receive do
        :release -> {:ok, %{provider_message_id: "held"}}
      after
        10_000 -> {:error, :never_released}
      end
    end
  end

  @bound 5_000

  setup do
    prev = for k <- [:delivery_provider, :delivery_env], do: {k, Application.get_env(:samen_core, k)}
    prev_mailer = Application.get_env(:samen_core, AuthMailer)
    Application.put_env(:samen_core, AuthMailer, async: true)
    Application.put_env(:samen_core, :delivery_provider, {Holding, %{notify: self()}})
    Application.put_env(:samen_core, :delivery_env, :prod)

    me = self()
    id = {__MODULE__, make_ref()}
    :telemetry.attach(id, [:samen, :core, :write, :error], fn _e, _m, meta, _c -> send(me, {:write_error, meta}) end, nil)

    on_exit(fn ->
      :telemetry.detach(id)
      for {k, v} <- prev, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      if prev_mailer == nil, do: Application.delete_env(:samen_core, AuthMailer), else: Application.put_env(:samen_core, AuthMailer, prev_mailer)
    end)

    :ok
  end

  defp dispatch(n), do: AuthMailer.dispatch_later(:email_verify, credential_id: "cred-#{n}", raw_token: "token-#{n}", code: "123456")

  defp release!(pid) do
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, @bound
  end

  test "the bound is the stated number" do
    assert AuthMailer.max_mail_tasks() == 200
  end

  test "a send past the bound is dropped and reported once; the caller still gets {:ok, :queued}" do
    bound = AuthMailer.max_mail_tasks()

    for n <- 1..bound, do: assert({:ok, :queued} = dispatch(n))
    held = for _ <- 1..bound, do: (assert_receive {:held, pid, _}, @bound; pid)
    refute_receive {:write_error, _}, 100

    assert {:ok, :queued} = dispatch(bound + 1)
    assert_receive {:write_error, %{write: :auth_mail_dispatch, cause: "max_children"}}, @bound
    refute_receive {:write_error, _}, 100
    refute_receive {:held, _, "cred-" <> _}, 100

    Enum.each(held, &release!/1)
  end

  test "a caller is answered when the supervisor is not running, and the drop is reported" do
    :ok = Supervisor.terminate_child(SamenCore.Supervisor, Samen.Delivery.TaskSupervisor)
    on_exit(fn -> Supervisor.restart_child(SamenCore.Supervisor, Samen.Delivery.TaskSupervisor) end)

    assert {:ok, :queued} = dispatch(1)
    assert_receive {:write_error, %{write: :auth_mail_dispatch, cause: "exit"}}, @bound
  end
end
