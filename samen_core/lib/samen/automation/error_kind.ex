defmodule Samen.Automation.ErrorKind do
  @moduledoc false
  # The closed set of error kinds a run stores (ADR-039 §8.1), in one place: the `error_kind` column of `Automation.Run`
  # accepts `all/0`, and `Samen.Automation.RunRecord` stores `bound/1` of what an action answered.
  #
  # The set holds the reasons a run is skipped for, the engine's own kinds, and every kind an action of the library can
  # answer, those it passes on from a mail adapter or the egress guard included. An action's error is never text: a value
  # outside the set is stored as `:action_failed`. The kind an action answered itself stays in the run's outcome.

  @skipped ~w(conditions_unmet invalid_conditions killed loop depth_exceeded rate_tripped owner_unavailable
    invalid_definition already_open too_many_open_runs)a
  @engine ~w(action_failed internal_error raised unknown_action_kind too_many_moves)a

  @actions ~w(
    adapter_unconfigured delivery_failed escalate_failed escalate_unwired https_required incomplete_request
    invalid_args invalid_assigns invalid_at_attribute invalid_attribute invalid_attrs invalid_chain invalid_config
    invalid_deadline_minutes invalid_event_type invalid_id invalid_include invalid_limit invalid_offset_minutes
    invalid_query invalid_recipient invalid_resource invalid_schedule invalid_scheme invalid_tag
    invalid_tag_scope_config invalid_template_key invalid_to invalid_url invalid_user_id missing_resource_key
    missing_schedule missing_send_id no_automation_module no_org no_owner_attribute no_recipient no_subject_record
    no_tag_surface no_webhook_secret not_authorized not_configured not_found not_implemented notify_failed
    notify_unwired nxdomain recipient_unresolved record_not_found reminder_failed reminder_unwired send_failed
    sink_in_production socket_closed_remotely ssrf_blocked suppressed tag_create_failed tagging_create_failed timeout
    tool_failed unauthorized unavailable unknown_resource webhook_address_gone write_failed
  )a

  @all @skipped ++ @engine ++ @actions

  @doc "Every kind a run stores."
  @spec all() :: [atom()]
  def all, do: @all

  @doc """
  The kind a run stores for ANY value an action answered: a kind of the set as itself, an HTTP status (`:http_503`) as
  `:delivery_failed`, everything else (another atom, a tuple, a string, a map) as `:action_failed`. `nil` stays `nil`.
  """
  @spec bound(term()) :: atom() | nil
  def bound(nil), do: nil

  def bound(kind) when is_atom(kind) do
    cond do
      kind in @all -> kind
      Atom.to_string(kind) =~ ~r/\Ahttp_[0-9]{3}\z/ -> :delivery_failed
      true -> :action_failed
    end
  end

  def bound(_), do: :action_failed
end
