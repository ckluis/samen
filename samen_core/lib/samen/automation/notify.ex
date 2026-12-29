defmodule Samen.Automation.Notify do
  @moduledoc false
  # The `notify` action (ADR-039 §5.2 #1) — the minimal end-to-end proof T39 ships so
  # the engine can be exercised create→dispatch→run→effect. It routes through
  # `Samen.Notifications.Engine.emit/1`, so it inherits the whole masking posture for
  # free (INV-1): the engine is preference-gated, vault-routes the rendered body, and
  # the request this action builds carries the author's names of the workflow and the step
  # + an object ref — never a subject attribute value, never a `vt_*` token (ADR-039 §10.3,
  # the SlaBreach notification precedent).
  #
  # The text says which workflow it is and at which step, and holds no id. The run is named in the
  # metadata, and the inbox links to its page.
  #
  # ## Config (bounded)
  #
  #     %{"recipient" => "owner" | "org" | "<user_id>",
  #       "event_type" => "workflow.fired",           # bounded label
  #       "template_key" => "workflow_notify",         # framework copy key
  #       "channel" => "in_app" | "email"}             # in_app when it is left out
  #
  # No config field ever carries a subject value: `template_key` selects framework copy,
  # never interpolated PII. (Subject interpolation into notification bodies is a T40
  # concern, and even there the interpolated attribute must be condition-eligible.)

  @behaviour Samen.Automation.Action

  use Gettext, backend: Samen.Gettext

  alias Samen.Automation.Actions.Support
  alias Samen.Automation.Context

  @channels %{"in_app" => :in_app, "email" => :email}

  @impl true
  def kind, do: :notify

  @impl true
  def suite, do: :kernel

  @impl true
  def validate(config, _resource_key) when is_map(config) do
    recipient = config["recipient"] || config[:recipient] || "owner"
    event_type = config["event_type"] || config[:event_type] || "workflow.fired"
    template_key = config["template_key"] || config[:template_key] || "workflow_notify"
    channel = config["channel"] || config[:channel] || "in_app"

    cond do
      not is_binary(recipient) or recipient == "" ->
        {:error, :invalid_recipient}

      not is_binary(event_type) or event_type == "" ->
        {:error, :invalid_event_type}

      not is_map_key(@channels, channel) ->
        {:error, :invalid_config}

      true ->
        {:ok,
         %{
           "recipient" => recipient,
           "event_type" => event_type,
           "template_key" => to_string(template_key),
           "channel" => channel
         }}
    end
  end

  def validate(_config, _resource_key), do: {:error, :invalid_config}

  @impl true
  def run(config, %Context{} = ctx) do
    with {:ok, recipient_id} <- Support.resolve_recipient(config["recipient"] || config[:recipient] || "owner", ctx) do
      request = %{
        org_id: ctx.org_id,
        recipient_id: recipient_id,
        event_type: config["event_type"] || config[:event_type] || "workflow.fired",
        channel: Map.fetch!(@channels, config["channel"] || config[:channel] || "in_app"),
        # The object ref travels, subject data never does.
        rendered_body: fn -> text(ctx) end,
        subject_ref: ctx.subject_ref,
        metadata: if(ctx.run_id, do: %{"workflow_id" => ctx.workflow_id, "run_id" => ctx.run_id}, else: %{"workflow_id" => ctx.workflow_id})
      }

      case Samen.Notifications.Engine.emit(request, notify_opts()) do
        {:ok, :suppressed} -> {:ok, %{kind: :notify, status: :suppressed}}
        {:ok, notification} -> {:ok, %{kind: :notify, status: :sent, notification_id: id(notification)}}
        {:error, reason} -> {:error, error_kind(reason)}
      end
    end
  end

  # The author's names for the workflow and the step. No id, and nothing of the record.
  defp text(%Context{workflow_name: name, step_title: title}) do
    case {named?(name), named?(title)} do
      {true, true} -> gettext("The workflow \"%{workflow}\" reached the step \"%{step}\".", workflow: name, step: title)
      {true, false} -> gettext("The workflow \"%{workflow}\" has a message for you.", workflow: name)
      {false, true} -> gettext("A workflow reached the step \"%{step}\".", step: title)
      {false, false} -> gettext("A workflow has a message for you.")
    end
  end

  defp named?(text), do: is_binary(text) and String.trim(text) != ""

  defp notify_opts do
    :samen_core
    |> Application.get_env(Samen.Notifications.Engine, [])
    |> Keyword.take([:notification_module, :preference_module, :repo, :broadcaster])
  end

  defp id(%{id: id}), do: id
  defp id(_), do: nil

  defp error_kind(:no_notification_module), do: :notify_unwired
  defp error_kind(reason) when is_atom(reason), do: reason
  defp error_kind(_), do: :notify_failed
end
