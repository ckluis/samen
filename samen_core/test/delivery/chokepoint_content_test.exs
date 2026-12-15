defmodule Samen.Delivery.ChokepointContentTest do
  @moduledoc """
  What a send carries (`:content`) is separate from how the provider is configured: a mail whose provider comes from
  `config :samen_core, :delivery_provider` reaches that provider with its subject, both bodies, its link and its
  recipient resolver; a host that wired a provider through the per-worker config keeps working.
  """
  use ExUnit.Case, async: false

  alias Samen.Delivery.{AuthMailer, Chokepoint, Message}
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Test.RecordingMailProvider

  setup do
    prev = for k <- [:delivery_provider, :delivery_env], do: {k, Application.get_env(:samen_core, k)}
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    prev_mkt = Application.get_env(:samen_core, Samen.Scopes.Marketing.SendWorker)

    on_exit(fn ->
      for {k, v} <- prev do
        if v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v)
      end

      restore(EmailWorker, prev_worker)
      restore(Samen.Scopes.Marketing.SendWorker, prev_mkt)
    end)

    Application.delete_env(:samen_core, EmailWorker)
    Application.delete_env(:samen_core, Samen.Scopes.Marketing.SendWorker)
    Application.put_env(:samen_core, :delivery_env, :prod)
    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, val), do: Application.put_env(:samen_core, key, val)

  test "an :email_verify dispatch reaches the configured provider with its subject, both bodies, the code and the link" do
    Application.put_env(:samen_core, :delivery_provider, {RecordingMailProvider, %{notify: self(), from: "noreply@example.test"}})

    assert {:ok, _} =
             AuthMailer.dispatch(:email_verify,
               credential_id: Ecto.UUID.generate(),
               raw_token: "tok-abc",
               code: "123456",
               base_url: "https://app.example.test"
             )

    assert_received {:recorded_delivery, %Message{template_id: "email_verify"}, config}
    assert config.from == "noreply@example.test"
    assert config.subject =~ "Verify"
    assert config.text_body =~ "123456"
    assert config.text_body =~ "https://app.example.test/verify/tok-abc"
    assert config.html_body =~ "123456"
    assert config.html_body =~ "https://app.example.test/verify/tok-abc"
    assert config.action_link == "https://app.example.test/verify/tok-abc"
    assert is_function(config.resolve_recipient, 1)
  end

  test "content wins over a key of the provider config with the same name, and the rest of the config stays" do
    Application.put_env(:samen_core, :delivery_provider, {RecordingMailProvider, %{notify: self(), subject: "provider subject", keep: 1}})
    message = %Message{send_id: Ecto.UUID.generate(), org_id: nil, to_subscriber_id: Ecto.UUID.generate()}

    assert {:ok, _} = Chokepoint.send(message, env: :prod, content: %{subject: "this send", text_body: "t"})

    assert_received {:recorded_delivery, _, config}
    assert config.subject == "this send"
    assert config.keep == 1
  end

  test "an app that wired a provider through the per-worker config gets the same content" do
    Application.delete_env(:samen_core, :delivery_provider)
    Application.put_env(:samen_core, EmailWorker, adapter: RecordingMailProvider, adapter_config: %{notify: self()})

    assert {:ok, _} =
             AuthMailer.dispatch(:password_reset, credential_id: Ecto.UUID.generate(), raw_token: "tok-r")

    assert_received {:recorded_delivery, %Message{template_id: "password_reset"}, config}
    assert config.subject =~ "eset"
    assert config.action_link == "/reset/tok-r"
    assert config.notify == self()
  end
end
