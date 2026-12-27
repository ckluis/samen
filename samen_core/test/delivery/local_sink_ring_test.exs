defmodule Samen.Delivery.LocalSinkRingTest do
  @moduledoc """
  `Samen.Delivery.LocalSink` keeps the rendered content a send carries in a bounded, in-memory ring and logs only
  the token-only line: the ring holds at most `Ring.capacity/0` messages, the newest first; a bare envelope is not
  kept; and no subject, body, link or token reaches a log line.

  The module is `async: false` and selects its own messages by a unique marker, never by position.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Delivery.LocalSink
  alias Samen.Delivery.LocalSink.Ring
  alias Samen.Delivery.Message

  setup do
    prev_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: prev_level) end)
    :ok
  end

  defp marker, do: "m#{System.unique_integer([:positive])}"

  defp envelope(id), do: %Message{send_id: id, org_id: nil, to_subscriber_id: "cred-#{id}", template_id: "email_verify"}

  defp content(m),
    do: %{subject: "subject #{m}", text_body: "body #{m}", html_body: "<p>#{m}</p>", action_link: "/verify/#{m}"}

  test "a send that carries content is kept, with its subject, body and link" do
    m = marker()
    assert {:ok, %{sink: true, content_kept: true}} = LocalSink.deliver(envelope(m), content(m))

    assert %{subject: "subject " <> ^m, text_body: "body " <> ^m, action_link: "/verify/" <> ^m} = LocalSink.message(m)
    assert m in Enum.map(LocalSink.messages(), & &1.id)
  end

  test "a bare envelope is captured, logged and not kept" do
    m = marker()
    assert {:ok, %{sink: true, content_kept: false}} = LocalSink.deliver(envelope(m), %{})
    assert LocalSink.message(m) == nil
  end

  test "the ring keeps the newest capacity messages: capacity + 1 sends evict the oldest" do
    n = Ring.capacity()
    ids = for _ <- 1..(n + 1), do: marker()
    for id <- ids, do: LocalSink.deliver(envelope(id), content(id))

    kept = Enum.map(LocalSink.messages(), & &1.id)

    # the ring never holds more than its capacity, and after capacity + 1 writes it holds exactly that many
    assert length(kept) == n
    # the table itself is bounded, not only what list/0 returns
    assert Ring.size() == n
    # of OUR ids, the oldest is gone and the rest are kept, newest first (other writers' ids are ignored)
    assert Enum.filter(kept, &(&1 in ids)) == ids |> Enum.drop(1) |> Enum.reverse() |> Enum.filter(&(&1 in kept))
    assert LocalSink.message(hd(ids)) == nil
    assert List.last(ids) in kept
  end

  test "the capacity is the documented fifty" do
    assert Ring.capacity() == 50
  end

  test "no subject, body, link or token reaches a log line" do
    m = marker()

    log = capture_log(fn -> LocalSink.deliver(envelope(m), content(m)) end)

    assert log =~ "captured (NOT delivered)"
    assert log =~ "template_id=email_verify"
    refute log =~ "subject #{m}"
    refute log =~ "body #{m}"
    refute log =~ "/verify/#{m}"
  end

  describe "in a production build" do
    defp prod_config(extra \\ %{}), do: Map.put(extra, :env_reader, fn -> :prod end)

    test "the sink is not configured and refuses every send: nothing is captured, nothing is logged as captured" do
      m = marker()
      refute LocalSink.configured?(prod_config())
      assert LocalSink.configured?(%{})

      log = capture_log(fn -> assert {:error, :sink_in_production} = LocalSink.deliver(envelope(m), Map.merge(content(m), prod_config())) end)

      assert LocalSink.message(m) == nil
      refute log =~ "captured (NOT delivered)"
    end

    test "the chokepoint blocks a sink handed over by any sender: never delivered, nothing kept" do
      m = marker()

      # what Sequences, notifications, digest, chat escalation and the support reply handler pass: a fallback adapter
      assert {:error, :adapter_unconfigured} =
               Samen.Delivery.Chokepoint.send(envelope(m), fallback_adapter: LocalSink, fallback_config: Map.merge(content(m), prod_config()), env: :prod)

      # the host default provider
      prev = Application.get_env(:samen_core, :delivery_provider)
      Application.put_env(:samen_core, :delivery_provider, {LocalSink, Map.merge(content(m), prod_config())})

      try do
        assert {:error, :adapter_unconfigured} = Samen.Delivery.Chokepoint.send(envelope(m), env: :prod)
      after
        if prev, do: Application.put_env(:samen_core, :delivery_provider, prev), else: Application.delete_env(:samen_core, :delivery_provider)
      end

      assert LocalSink.message(m) == nil
    end
  end

  describe "when the ring process is not running" do
    setup do
      :ok = Supervisor.terminate_child(SamenCore.Supervisor, Ring)
      on_exit(fn -> Supervisor.restart_child(SamenCore.Supervisor, Ring) end)
    end

    test "deliver does not raise: an honest receipt says the content was not kept, and the log says so" do
      m = marker()

      log =
        capture_log(fn ->
          assert {:ok, %{sink: true, content_kept: false}} = LocalSink.deliver(envelope(m), content(m))
        end)

      assert log =~ "content NOT kept"
      refute log =~ "subject #{m}"
      assert LocalSink.messages() == []
    end
  end

  describe "when the ring owner does not answer in time" do
    setup do
      :ok = Supervisor.terminate_child(SamenCore.Supervisor, Ring)
      # a stand-in registered under the owner's name that never replies (this test takes about one second: the call timeout)
      parent = self()
      pid = spawn(fn -> send(parent, :registered); receive do :never -> :ok end end)
      Process.register(pid, Ring)
      assert_receive :registered

      on_exit(fn ->
        # the owner starts again only when the name is free: a restart before that leaves the ring down for the tests after this one
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}
        assert {:ok, _} = Supervisor.restart_child(SamenCore.Supervisor, Ring)
      end)
    end

    test "put answers unavailable and deliver does not raise or hang" do
      m = marker()
      assert {:error, :unavailable} = Ring.put(%{id: m})

      assert {:ok, %{sink: true, content_kept: false}} = LocalSink.deliver(envelope(m), content(m))
    end
  end
end
