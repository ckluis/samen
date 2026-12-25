defmodule Samen.Marketing.EmailTest do
  @moduledoc "Where the link to unsubscribe stands in an email (ADR-014 §7)."
  use ExUnit.Case, async: false

  import SamenCore.Support.MarketingEmailFixture, only: [template!: 2, subscriber!: 2, email!: 3]

  alias Samen.Marketing.{Email, Unsubscribe}
  alias Samen.Scopes.Marketing.SendWorker
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.MarketingEmailFixture, as: Fixture
  alias SamenCore.Support.SuppressionFixture

  setup do
    Samen.TestSandbox.shared!(SamenCore.TestRepo)
    start_supervised!(%{id: Provider, start: {Provider, :start, []}})
    before = Fixture.clear()
    on_exit(fn -> Fixture.restore(before) end)
    Fixture.configure!(Provider)
    org = Ash.UUID.generate()
    %{org: org, person: subscriber!(org, "p@example.test")}
  end

  # The content the provider got, with LINK for the link of the headers.
  defp sent(ctx, template) do
    {_send, args} = email!(ctx.org, ctx.person, template!(ctx.org, template).id)
    assert SendWorker.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 20}) == :ok
    {"p@example.test", content} = List.last(Provider.sent())
    [{"List-Unsubscribe", "<" <> link} | _] = content.headers
    link = String.trim_trailing(link, ">")
    for key <- [:text_body, :html_body], do: content[key] && String.replace(content[key], link, "LINK")
  end

  test "it stands where the template says, in both bodies, and is not added a second time", ctx do
    assert sent(ctx, %{body_text: "Hi. Stop: {{unsubscribe_url}} Bye", body_html: ~s(<p>Hi</p><a href="{{unsubscribe_url}}">Stop</a><p>Bye</p>)}) ==
             ["Hi. Stop: LINK Bye", ~s(<p>Hi</p><a href="LINK">Stop</a><p>Bye</p>)]
  end

  test "without a place it is added at the end, in a whole page before the end of the body", ctx do
    line = ~s(<p style="font-size:12px"><a href="LINK">Unsubscribe</a></p>)
    assert sent(ctx, %{body_text: "Hi", body_html: "<p>Hi</p>"}) == ["Hi\n\n--\nUnsubscribe: LINK\n", "<p>Hi</p>" <> line]
    assert [_, html] = sent(ctx, %{body_text: "Hi", body_html: "<html><body><p>Hí </body></p></BODY ></html>"})
    assert html == "<html><body><p>Hí </body></p>" <> line <> "</BODY ></html>"
  end

  test "an email of plain text only stays one", ctx do
    assert sent(ctx, %{body_text: "Hi", body_html: nil}) == ["Hi\n\n--\nUnsubscribe: LINK\n", nil]
  end

  test "a contact of the CRM gets an email the same way, through the provider its caller falls back to", ctx do
    Application.delete_env(:samen_core, :delivery_provider)
    assert Email.ready(SuppressionFixture, ctx.org, %{}) == {:stop, :mail_not_configured}

    fallback = [fallback_adapter: Provider, fallback_config: %{}, env: :prod]
    assert Email.ready(SuppressionFixture, ctx.org, %{}, fallback) == {:ok, %{}}
    claims = %{org_id: ctx.org, kind: :contact, person_id: Ash.UUID.generate(), send_id: Ash.UUID.generate()}
    content = %{subject: "Step 1", text_body: "Hi", html_body: nil}
    assert {:ok, %{provider_message_id: _}} = Email.hand_over_to(SuppressionFixture, claims, "c@example.test", content, fallback)

    assert [{"c@example.test", %{subject: "Step 1", headers: [{"List-Unsubscribe", "<" <> link} | _]} = sent}] = Provider.sent()
    link = String.trim_trailing(link, ">")
    assert sent.text_body == "Hi\n\n--\nUnsubscribe: #{link}\n"
    assert Unsubscribe.verify(SuppressionFixture, link |> String.split("/") |> List.last()) == {:ok, claims}

    # the sender is judged as a template's is
    sender = %{from_address: "news@acme.example"}
    assert Email.ready(SuppressionFixture, ctx.org, sender, fallback) == {:stop, :sender_not_verified}
    Application.put_env(:samen_core, Samen.Delivery.Senders, verified: %{ctx.org => ["news@acme.example"]})
    assert Email.ready(SuppressionFixture, ctx.org, sender, fallback) == {:ok, %{from: "news@acme.example"}}
  end
end
