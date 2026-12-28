defmodule Samen.Marketing.Email do
  @moduledoc false
  # One marketing email, from a template to the provider's answer (ADR-014 §7). A campaign (`Samen.Marketing.CampaignRun`) and a single
  # email (`Samen.Scopes.Marketing.SendWorker`) use it, so the same holds for both:
  #
  #   * `prepare/3` says whether an email of this template can be sent as it should be: a provider is configured and carries headers, the
  #     template is there and switched on, the link to unsubscribe works, and the sender is verified. Otherwise the reason.
  #   * `mailable/3` says whether this person may be mailed now: subscribed, on neither suppression list, consent not withdrawn.
  #   * `hand_over/5` reads the address, puts the person's own link into the text, the HTML and the headers `List-Unsubscribe` and
  #     `List-Unsubscribe-Post` (RFC 8058), and calls the provider, unless the address is stopped in this organization.
  #
  # A person of the CRM who is no subscriber gets an email in the same way, from the parts these are made of: `ready/4` instead of a template,
  # `may_mail/4`, and `hand_over_to/5` with `kind: :contact` and the address the caller read.

  use Gettext, backend: Samen.Gettext

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Delivery.{Chokepoint, Message, Rendering, Senders, StoppedAddress, Suppression}
  alias Samen.Identity.Language
  alias Samen.Languages
  alias Samen.Marketing.{Consent, Mount, Unsubscribe}
  alias Samen.Observability.Failure
  alias Samen.Scopes.Marketing.SendWorker

  @placeholder "{{unsubscribe_url}}"

  @doc "What every email of the template `template_id` has in common, or why it cannot be sent."
  @spec prepare(Mount.t(), String.t(), String.t() | nil) :: {:ok, map()} | {:stop, atom()}
  def prepare(mount, org_id, template_id) do
    with {:ok, _adapter, _config} <- provider(org_id, provider_opts()),
         {:ok, template} <- template(mount, org_id, template_id),
         {:ok, sender} <- ready(mount.domain, org_id, template) do
      {:ok, Map.merge(sender, %{subject: template.subject_line, html_body: template.body_html, text_body: plain(template)})}
    else
      {:error, reason} -> {:stop, reason}
      {:stop, reason} -> {:stop, reason}
    end
  end

  @doc """
  Can an email with this sender (`from_name` and `from_address`, both optional) go for the organization? A provider is configured and carries
  headers, the link of `domain` works, and the sender is verified. Answers what the content has to carry for the sender, `%{}` or
  `%{from: sender}`. `provider` is what to fall back to, as the options of `Samen.Delivery.Chokepoint.send/2`.
  """
  @spec ready(module(), String.t(), map(), keyword()) :: {:ok, map()} | {:stop, atom()}
  def ready(domain, org_id, sender, provider \\ provider_opts()) do
    with {:ok, adapter, config} <- provider(org_id, provider),
         :ok <- headers(adapter),
         {:ok, _base} <- Unsubscribe.base(domain),
         {:ok, from} <- Senders.sender(org_id, sender, config) do
      {:ok, if(from, do: %{from: from}, else: %{})}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp provider(org_id, opts) do
    case Chokepoint.resolve(org_id, opts) do
      {:deliver, adapter, config} -> {:ok, adapter, config}
      {:blocked, _reason} -> {:error, :mail_not_configured}
    end
  end

  defp headers(adapter), do: if(:headers in adapter.capabilities(), do: :ok, else: {:error, :provider_without_headers})

  defp template(_mount, _org_id, nil), do: {:error, :template_missing}

  defp template(mount, org_id, id) do
    mount.template
    |> Ash.Query.filter(id == ^id and org_id == ^org_id)
    # authz-scope: the framework's own job; one row by id, bounded to the organization of the email
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil -> {:error, :template_missing}
      %{enabled: false} -> {:error, :template_disabled}
      template -> {:ok, template}
    end
  end

  # A provider wants a plain text beside the HTML. A template without one gets the words of its HTML.
  defp plain(%{body_text: text, body_html: html}) do
    if is_binary(html) and String.trim(text || "") == "", do: text(html), else: text
  end

  defp text(html) do
    html
    |> then(&Regex.replace(~r/<(script|style)\b.*?<\/\1\s*>/is, &1, ""))
    |> then(&Regex.replace(~r/<br\s*\/?>|<\/(p|div|h[1-6]|li|tr)\s*>/i, &1, "\n"))
    |> then(&Regex.replace(~r/<[^>]*>/s, &1, ""))
    |> String.replace(["&nbsp;", "&lt;", "&gt;", "&quot;", "&#39;"], &Map.fetch!(%{"&nbsp;" => " ", "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&#39;" => "'"}, &1))
    |> String.replace("&amp;", "&")
    |> String.trim()
  end

  # -- the person -----------------------------------------------------------------------------------------------------

  @doc "May this person be mailed now? The row of the subscriber, `{:refuse, reason}`, or `{:error, :unavailable}` when a list cannot be read."
  @spec mailable(Mount.t(), String.t(), String.t()) :: {:ok, Ash.Resource.Record.t()} | {:refuse, atom()} | {:error, :unavailable}
  def mailable(mount, org_id, subscriber_id) do
    subscriber =
      mount.subscriber
      |> Ash.Query.filter(id == ^subscriber_id and org_id == ^org_id)
      |> Ash.Query.ensure_selected([:email, :status])
      # authz-scope: the framework's own job; one subscriber by id, bounded to the organization of the email
      |> Ash.read_one!(authorize?: false)

    with {:ok, subscriber} <- subscribed(subscriber),
         {:ok, false} <- on_list(mount, org_id, subscriber_id),
         :ok <- may_mail(mount.repo, org_id, :subscriber, subscriber_id),
         {:ok, consent} when consent != :withdrawn <- Consent.state_result(mount.consent_event, org_id, subscriber_id) do
      {:ok, subscriber}
    else
      {:ok, true} -> {:refuse, :suppression_list}
      {:ok, :withdrawn} -> {:refuse, :consent_withdrawn}
      other -> other
    end
  end

  @doc """
  Is this person on the list of the delivery layer? All there is to read for a contact, and one part of `mailable/3` for a subscriber.
  """
  @spec may_mail(module(), String.t(), Unsubscribe.kind(), String.t()) :: :ok | {:refuse, :suppression_list} | {:error, :unavailable}
  def may_mail(repo, org_id, kind, person_id) do
    # The list a contact is put on is read here itself: the check of the chokepoint is the app's to name, and may be another or none.
    with {:ok, false} <- Chokepoint.suppression(org_id, person_id),
         false <- kind == :contact and Suppression.suppressed?(repo, org_id, person_id) do
      :ok
    else
      {:error, :unavailable} = unavailable -> unavailable
      _on_a_list -> {:refuse, :suppression_list}
    end
  end

  defp subscribed(nil), do: {:refuse, :subscriber_removed}
  defp subscribed(%{status: :active} = subscriber), do: {:ok, subscriber}
  defp subscribed(%{status: status}), do: {:refuse, status}

  defp on_list(mount, org_id, subscriber_id) do
    {:ok, mount.repo.exists?(from(l in mount.suppression, where: l.org_id == ^org_id and l.subscriber_id == ^subscriber_id and l.active == ^true))}
  end

  # -- the provider ---------------------------------------------------------------------------------------------------

  @doc """
  Send the email `send_id` to `subscriber` with the `content` of `prepare/3`. `:no_address` for a person whose address is
  gone, `:unreadable` when it could not be read, and otherwise what `hand_over_to/5` answers.
  """
  @spec hand_over(Mount.t(), String.t(), String.t(), Ash.Resource.Record.t(), map()) :: {:ok, map()} | {:error, term()} | :no_address | :unreadable
  def hand_over(mount, org_id, send_id, subscriber, content) do
    with {:ok, address} <- address(mount, subscriber),
         do: hand_over_to(mount.domain, %{org_id: org_id, kind: :subscriber, person_id: subscriber.id, send_id: send_id}, address, content)
  end

  @doc """
  Send one email to `address`, with the link of `domain` for the person that `claims` names. `content` has `:subject`, `:text_body` and
  `:html_body`, and `:from` when `ready/4` says so. The provider's answer; `{:error, :suppressed}` when the organization writes nothing to
  this address (`Samen.Delivery.StoppedAddress`); or `:unreadable` when that list or the key of the link could not be read. With these two
  nothing left. `provider` as in `ready/4`.
  """
  @spec hand_over_to(module(), Unsubscribe.claims(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()} | :unreadable
  def hand_over_to(domain, claims, address, content, provider \\ provider_opts()) do
    with {:ok, false} <- StoppedAddress.stopped?(repo(domain), claims.org_id, address),
         {:ok, link} <- Unsubscribe.link(domain, claims) do
      call(claims, content |> with_link(link, claims.org_id) |> Map.put(:resolve_recipient, fn %Message{} -> {:ok, address} end), provider)
    else
      {:ok, true} -> {:error, :suppressed}
      {:error, _no_list_or_no_link} -> :unreadable
    end
  end

  defp repo(domain) do
    {:ok, mount} = with {:error, :unknown_mount} <- Mount.fetch(domain), do: Samen.Sequences.Mount.fetch(domain)
    mount.repo
  end

  defp address(mount, subscriber) do
    [resolved] = PiiResolution.resolve([subscriber], mount.subscriber, %{plane: :tenant}, repo: mount.repo)

    case resolved.email do
      email when is_binary(email) -> if String.trim(email) == "", do: :no_address, else: {:ok, String.trim(email)}
      nil -> :no_address
      _masked -> if Samen.Vault.vault_state(subscriber.id, mount.repo) == :live, do: :unreadable, else: :no_address
    end
  end

  # The line with the link is in the default language of the organization that writes: its reader has no account.
  defp with_link(content, link, org_id) do
    {text_line, html_line} =
      Languages.with_language(Language.of_recipient(org_id), fn ->
        {dgettext("mail", "Unsubscribe: %{link}", link: link), dgettext("mail", "Unsubscribe")}
      end)

    content
    |> Map.merge(%{
      text_body: text_link(content.text_body || "", link, text_line),
      html_body: html_link(content.html_body, link, html_line),
      headers: [{"List-Unsubscribe", "<#{link}>"}, {"List-Unsubscribe-Post", "List-Unsubscribe=One-Click"}]
    })
  end

  defp text_link(text, link, line) do
    if String.contains?(text, @placeholder), do: String.replace(text, @placeholder, link), else: text <> "\n\n--\n#{line}\n"
  end

  defp html_link(html, link, words) when is_binary(html) and html != "" do
    line = ~s(<p style="font-size:12px"><a href="#{link}">#{Rendering.html_safe(words)}</a></p>)

    cond do
      String.contains?(html, @placeholder) -> String.replace(html, @placeholder, link)
      # before the last closing tag of the body, where the template is a whole page
      match = html |> then(&Regex.scan(~r/<\/body\s*>/i, &1, return: :index)) |> List.last() -> at(html, elem(hd(match), 0), line)
      true -> html <> line
    end
  end

  defp html_link(no_html, _link, _words), do: no_html

  defp at(html, position, line), do: binary_part(html, 0, position) <> line <> binary_part(html, position, byte_size(html) - position)

  defp call(claims, content, provider) do
    Chokepoint.send(%Message{send_id: claims.send_id, org_id: claims.org_id, to_subscriber_id: claims.person_id}, [content: content] ++ provider)
  rescue
    e ->
      Failure.report_write(:marketing_email_deliver, claims.org_id, e)
      {:error, :raised}
  end

  defp provider_opts do
    [fallback_adapter: SendWorker.resolve_adapter(), fallback_config: SendWorker.adapter_config(), env: SendWorker.env()]
  end
end
