defmodule Samen.Sequences.Sending do
  @moduledoc false
  # What the email of a workflow run needs of the app's Outreach mount and of its mail provider: whether one can be sent at all, the call, and
  # what the answer means for the email's row. `Samen.Automation.EmailWorker` decides when, and takes the row before the call
  # (`Samen.Delivery.Claim`), so an email leaves at most once.
  #
  # The provider is the one of `config :samen_core, :delivery_provider`. Without one, a test build uses `Samen.Delivery.LocalSink`, and any
  # other one sends nothing: the row is `:blocked` with the reason.
  #
  # When the last ten emails of an organization all failed at the provider, the next ones wait a quarter of an hour, so that an outage does not
  # leave a person with a decision for everybody.

  import Ecto.Query, only: [from: 2]

  alias Samen.Delivery.Claim
  alias Samen.Marketing.Email
  alias Samen.Sequences.{Contact, Mount}

  @compiled_env Mix.env()

  # So many emails of an organization in a row that failed at the provider let the next ones wait.
  @streak 10
  @pause_seconds 900

  @doc "What every email to a contact of `org_id` has in common, or why none can be sent now."
  @spec ready(Mount.t(), String.t()) :: {:ok, map()} | {:stop, atom()}
  def ready(%{contact: nil}, _org_id), do: {:stop, :no_contact_resource}
  def ready(mount, org_id), do: Email.ready(mount.domain, org_id, %{}, env: env())

  @doc """
  `{:stop, :provider_failing}` when the last ten emails of the organization all failed at the provider and the last one a short while ago;
  try again after `pause_seconds/0`. `ref` has the `repo` and the `rows` of `Samen.Delivery.Claim`.
  """
  @spec provider_works(map()) :: :ok | {:stop, :provider_failing}
  def provider_works(ref) do
    last = ref.repo.all(from(s in ref.rows, where: not is_nil(s.taken_at) and s.status in ^[:delivered, :failed], order_by: [desc: s.taken_at], limit: @streak))

    if length(last) == @streak and Enum.all?(last, &(&1.reason == :provider_error)) and DateTime.diff(DateTime.utc_now(), hd(last).taken_at) < @pause_seconds,
      do: {:stop, :provider_failing},
      else: :ok
  end

  @doc "How long the next emails wait while the provider fails."
  @spec pause_seconds() :: pos_integer()
  def pause_seconds, do: @pause_seconds

  @doc "Give a taken email to the provider. What it answered, `:no_address`, or `:unreadable` when the vault does not tell the address now."
  @spec answer(map(), struct(), map()) :: {:ok, map()} | {:error, term()} | :no_address | :unreadable
  def answer(ref, contact, content) do
    with {:ok, address} <- Contact.address(ref.mount, contact) do
      claims = %{org_id: ref.org_id, kind: :contact, person_id: contact.id, send_id: ref.id}
      Email.hand_over_to(ref.mount.domain, claims, address, content, env: env())
    end
  end

  @doc "Write what `answer/3` answered on the email's row: the results of `Samen.Delivery.Claim.settle/3`, and `{:back, :unreadable}`."
  @spec written(map(), term()) :: :delivered | {:refused, atom()} | {:back, term()} | {:failed, atom()}
  def written(ref, answer)
  def written(ref, :no_address), do: Claim.refuse(ref, ref.id, :no_address)
  def written(ref, :unreadable), do: Claim.back(ref, ref.id, :unreadable)
  def written(ref, answer), do: Claim.settle(ref, ref.id, answer)

  @doc "The content of an email from the `subject` and the `text` a person of the tenant wrote: the HTML part is that text, escaped."
  @spec text(map()) :: %{subject: String.t(), text_body: String.t(), html_body: String.t()}
  def text(%{"subject" => subject, "text" => text}), do: %{subject: subject, text_body: text, html_body: Samen.Delivery.Rendering.html_from_text(text)}

  defp env, do: Application.get_env(:samen_core, :delivery_env, @compiled_env)
end
