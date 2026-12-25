defmodule SamenCore.Support.MarketingEmailFixture do
  @moduledoc """
  What a marketing email needs before it can go: a provider that carries headers, the address of the app and the path of the page to
  unsubscribe, a template and a person. `configure!/2` sets the application environment; `restore/1` in `on_exit` puts it back.
  """

  alias SamenCore.Support.SuppressionFixture
  alias SamenCore.Support.SuppressionFixture.{Send, Subscriber, Template}

  @keys [
    :delivery_provider,
    :delivery_provider_overrides,
    :delivery_env,
    Samen.Scopes.Marketing.SendWorker,
    Samen.Marketing.Campaigns,
    Samen.Marketing.Unsubscribe,
    Samen.Delivery.Senders,
    Samen.Delivery.AuthMailer,
    Samen.Delivery.Chokepoint
  ]

  @base "https://app.example.test/unsubscribe"

  @doc "Where the links to unsubscribe start."
  def base, do: @base

  @doc "The environment as it is, for `restore/1`; then nothing of it is set."
  def clear do
    before = Map.new(@keys, &{&1, Application.fetch_env(:samen_core, &1)})
    for key <- @keys, do: Application.delete_env(:samen_core, key)
    before
  end

  def restore(before) do
    for {key, value} <- before do
      case value do
        {:ok, value} -> Application.put_env(:samen_core, key, value)
        :error -> Application.delete_env(:samen_core, key)
      end
    end
  end

  def configure!(provider, config \\ %{}) do
    Application.put_env(:samen_core, :delivery_env, :prod)
    Application.put_env(:samen_core, :delivery_provider, {provider, config})
    Application.put_env(:samen_core, Samen.Delivery.AuthMailer, base_url: "https://app.example.test/")
    Application.put_env(:samen_core, Samen.Marketing.Unsubscribe, paths: %{SuppressionFixture => "/unsubscribe"})
  end

  def create!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()

  def template!(org, attrs \\ %{}),
    do: create!(Template, Map.merge(%{org_id: org, name: "Letter", subject_line: "News", body_html: "<p>Hello <b>you</b></p><p>1 &lt; 2</p>"}, attrs))

  def subscriber!(org, email, attrs \\ %{}), do: create!(Subscriber, Map.merge(%{org_id: org, email: email}, attrs))

  @doc "A queued single email, and the arguments of its job."
  def email!(org, subscriber, template_id) do
    send =
      Send
      |> Ash.Changeset.for_create(:create_checked, %{org_id: org, subscriber_id: subscriber.id, template_id: template_id}, authorize?: false)
      |> Ash.create!()

    {send, %{"mount" => inspect_name(), "send_id" => send.id, "org_id" => org, "subscriber_id" => subscriber.id}}
  end

  defp inspect_name, do: Atom.to_string(SuppressionFixture)
end
