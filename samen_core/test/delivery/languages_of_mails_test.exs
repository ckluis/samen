defmodule Samen.Delivery.LanguagesOfMailsTest do
  @moduledoc """
  The mails of the framework besides those of signing in, each in the language it is given, and in English byte for byte as they are.

  The app of these tests offers `en_XA`, whose texts are English in brackets: a text without brackets did not pass through Gettext.
  """
  use ExUnit.Case, async: false

  alias Samen.Delivery.{Message, Rendering}
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Languages

  setup do
    before = Application.get_env(:samen_core, Languages)
    Application.put_env(:samen_core, Languages, offered: ["en", "en_XA"])
    on_exit(fn -> if(before, do: Application.put_env(:samen_core, Languages, before), else: Application.delete_env(:samen_core, Languages)) end)
    # the language of whoever caused the mail, which no mail may take
    Gettext.put_locale("nl")
    :ok
  end

  # What is left of a mail when the texts in brackets, the tags and the links are gone.
  defp outside(text), do: text |> String.replace(~r/<[^>]+>|\[[^\]]*\]|https?:[^\s<]+/, " ") |> String.replace(~r/[\s:—-]+/u, " ") |> String.trim()

  test "every lifecycle mail is in the language it is given, in all of its parts" do
    for event <- EmailWorker.events() do
      for part <- event |> Rendering.lifecycle_content("en_XA") |> Tuple.to_list(), do: assert(outside(part) == "", "#{event}: #{part}")
      # CONTROL: in English there is nothing in brackets
      for part <- event |> Rendering.lifecycle_content("en") |> Tuple.to_list(), do: refute(part =~ "[")
    end

    assert Gettext.get_locale() == "nl"
  end

  test "the survey is in the language it is given; its link is the same" do
    {subject, text, html} = Rendering.csat_survey_content("tok", "en_XA", base_url: "https://app.test")
    assert subject == "[How did we do?]"
    for part <- [text, html], do: assert(outside(part) == "" and part =~ "https://app.test/support/csat/tok")

    assert {"How did we do?", text, html} = Rendering.csat_survey_content("tok", "en")
    assert text =~ "Rate your experience:\n/support/csat/tok\n\nThis link is single-use and expires in 30 days.\n"
    assert html =~ ~s(<p><a href="/support/csat/tok">Rate your experience</a></p>)
  end

  test "a mail made with a template is in the language named with it, else in the app's default" do
    recipient = %{id: Ash.UUID.generate(), emails: "a@example.test", display_name: "Ann"}
    message = %Message{send_id: "s", org_id: "o", to_subscriber_id: "u"}
    sent = &Rendering.render_for_send(message, recipient, SamenCore.Support.NotificationFixture.Notification, &1)

    assert %{subject: "[Your account update]", text_body: "[Hello Ann,]" <> _} = sent.(language: "en_XA")
    assert %{subject: "Your account update", text_body: "Hello Ann,\n\nThis message was sent to a@example.test.\n" <> _} = sent.([])
    assert %{subject: "nl"} = sent.(template: fn _ -> {Languages.name("nl") && "nl", "", ""} end)
  end

  test "a template writes its times in the zone named with it, else in the app's default, whatever that of the process is" do
    recipient = %{id: Ash.UUID.generate(), emails: "a@example.test", display_name: "Ann"}
    message = %Message{send_id: "s", org_id: "o", to_subscriber_id: "u"}
    template = fn _ -> {Samen.Format.datetime(~U[2026-12-26 23:30:00Z]), "", ""} end
    sent = &Rendering.render_for_send(message, recipient, SamenCore.Support.NotificationFixture.Notification, [{:template, template} | &1]).subject

    Samen.TimeZones.with_zone("Asia/Tokyo", fn ->
      assert sent.(time_zone: "Europe/Amsterdam") == "2026-12-27 00:30"
      assert sent.([]) == "2026-12-26 23:30"
      assert Samen.TimeZones.current() == "Asia/Tokyo"
    end)
  end
end
