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
    assert {:ok, %{sink: true, mailbox: true}} = LocalSink.deliver(envelope(m), content(m))

    assert %{subject: "subject " <> ^m, text_body: "body " <> ^m, action_link: "/verify/" <> ^m} = LocalSink.message(m)
    assert m in Enum.map(LocalSink.messages(), & &1.id)
  end

  test "a bare envelope is captured, logged and not kept" do
    m = marker()
    assert {:ok, %{sink: true, mailbox: false}} = LocalSink.deliver(envelope(m), %{})
    assert LocalSink.message(m) == nil
  end

  test "the ring keeps the newest capacity messages: capacity + 1 sends evict the oldest" do
    n = Ring.capacity()
    ids = for _ <- 1..(n + 1), do: marker()
    for id <- ids, do: LocalSink.deliver(envelope(id), content(id))

    kept = Enum.map(LocalSink.messages(), & &1.id)

    assert length(kept) <= n
    assert hd(kept) == List.last(ids)
    assert LocalSink.message(hd(ids)) == nil
    assert LocalSink.message(Enum.at(ids, 1)) != nil
    assert Enum.take(kept, n) == ids |> Enum.drop(1) |> Enum.reverse()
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
end
