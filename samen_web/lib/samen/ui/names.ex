defmodule Samen.UI.Names do
  @moduledoc """
  A value of a closed list, such as the status of a campaign or the role of a member, as the page prints it, in the language of the page.

      <.pill>{Samen.UI.Names.name(@campaign.status)}</.pill>     # :in_progress is "in_progress"
      <dd>{Samen.UI.Names.words(@campaign.status)}</dd>          # "In progress"

  The translations of these names are the domain `names` (`priv/gettext/names.pot`), where each stands as it is stored: `in_progress`. A value that is not
  in there, one of the app's own lists for example, is shown as it is; the app adds its translation to `names.po` of its language.
  """
  use Gettext, backend: Samen.Web.Gettext

  # The values of the framework's lists. A test holds this against the resources.
  @names ~w(
    ach action_failed active activity adapter_unconfigured address_unreadable admin admin_added advanced_reporting agent allow
    already_open analytics analyze annual api api_access api_calls approved archived audio audit_log auth_failed automation
    awaiting_approval backfill_snapshot bank_transfer basic beta billing blank blocked blue board bounced budget_exhausted
    calendar call callout cancelled card chart chat chat_mention churn classify click clicked clock closed cold_outreach
    complained complete completed component_event conditions_unmet confirm_code confirm_code_account connected
    consent_withdrawn contact_removed contacted context_exhausted contraction converted crash create created credential crm
    cross_plane custom_domains custom_metric customer daily dashboard default deleted deletion deliverability delivered
    delivery_failed deny deprecated depth_exceeded deregistered destroy destroyed discarded disconnected disqualified document
    done draft ed25519 email email_bidx email_change email_verify embed embedded engine eq error escalate_failed
    escalate_unwired escalating escalation escalation_step event events exhausted exit expansion experiment expired extract
    failed first_run.completed flag.assignment fleet_heartbeat fleet_probe footer ga gallery gantt gave_up generate generic
    google granted gray green handed_to_provider health_index health_status heartbeat hero high https_required identity image
    import in in_app in_progress inactive inbound incomplete_request infected info initiator_opt_in internal internal_error interrupted
    invalid_args invalid_assigns invalid_at_attribute invalid_attribute invalid_attrs invalid_chain invalid_conditions
    invalid_config invalid_deadline_minutes invalid_definition invalid_event_type invalid_id invalid_include invalid_limit
    invalid_offset_minutes invalid_query invalid_recipient invalid_resource invalid_schedule invalid_scheme invalid_tag
    invalid_tag_scope_config invalid_template_key invalid_to invalid_url invalid_user_id invoice.open invoice.paid is join
    kanban killed leave loop lost low macro mail_not_configured main manual marketing marketing.send.blocked
    marketing.send.failed masked meeting member message messages missing_resource_key missing_schedule missing_send_id monthly
    mount neq new no_address no_automation_module no_contact_resource no_org no_owner_attribute no_recipient no_recipients
    no_rule no_subject_record no_tag_surface no_webhook_secret nobody_reached noop normal not_authorized not_configured
    not_found not_implemented not_in note notify_failed notify_unwired nxdomain off ok on on_hold onboarding one_time open
    opened operator operator_staff orange other outbound outreach owner owner_unavailable paid params password_reset past_due
    paused pending pink price_change priority_support processing product_updates proposal proposed provider_error
    provider_failing provider_without_headers public published pull purple push qualified quarantined queued raised
    rate_tripped reactivation read recipient_unresolved recommend record record.created record_not_found red referral rejected
    reminder_failed reminder_unwired render replied reply requires_action resolution resolved resource_event richtext
    rollout_out running schedule scheduled search search.used seats segment_missing self send_failed sender_invalid
    sender_not_verified sending sent sepa session session.signed_in shared_secret shutdown sidebar sink_in_production skipped
    sla_breach sms socket_closed_remotely sso ssrf_blocked status_change stopped storage_gb subscriber_removed succeeded
    suite_off summarize supervisor support suppressed suppression_list suspended system table tag_create_failed
    tagging_create_failed targeted task teal template_disabled template_missing tenant tenant_internal tenant_wide testimonial
    timeline timeout too_many_moves too_many_open_runs tool_failed totp_pending transactional tree trialing truncated
    unauthorized unavailable uncollectible unknown_action_kind unknown_resource unlimited_seats unpaid unreachable
    unsubscribe_not_set_up unsubscribed update updated urgent user utility video viewer void waiting web webhook
    webhook_address_gone weekly withdrawn won work workflow.fired workflow_decision write write_failed yellow
  )

  # The fields of the records that a card, a form or a list of someone's data names.
  @fields ~w(
    address amount_cents amount_due_cents amount_paid_cents archived_at attachments attendees audience_after
    audience_read_at billing_email billing_name body body_html body_template body_text breached cancel_at cancelled_at
    category channel close_date closed_at comments completed_at connected_at consent_at content_type counterparty_address
    created_via currency current_period_end current_period_start current_step cursor description direction disclosure_mode
    display_name domain due_at due_date emails enabled ends_at enrolled_at event_type expires_at expose_identity_to_support
    failure_code failure_reason feature features file_name filename filter_criteria first_response_minutes from_address
    from_name from_status full_name handle hosted_invoice_url hosted_receipt_url idempotency_key identity_shared industry
    ingested_at interval job_title kind label language last4 last_error last_synced_at limit line_items location
    max_concurrent_sessions message_type metadata metric mrr_after_cents mrr_before_cents mrr_delta_cents name new_email
    next_send_at notes occurred_at onboarded_at paid_at party paused_reason payment_method_type period_end period_start
    phones plan principal_kind priority probability provider purpose quantity queued_at read_at reason recurrence refs
    rendered_body reply_cutoff_at reported_at reported_quantity resolve_minutes resolved_at responded_at role run
    scheduled_at score secure_body sender_party sender_type sent_at size size_bytes sla_breach_at slug source stage_order
    stage_type started_at starts_at status step_index steps storage_key subject subject_hash subject_key subject_line
    subscription_items suppressed_at suspended_at tags taken_at tax_amount_cents tax_lines thread_key time_zone timezone
    title to_status trial_end unit_amount value visit website
  )

  # What `mix gettext.extract` collects.
  defmacrop listed, do: for(name <- @names ++ @fields, do: quote(do: dgettext_noop("names", unquote(name))))

  @doc false
  # the names that have a place in the translations
  @spec all() :: [String.t()]
  def all, do: listed()

  @doc "A value as it is stored: `:in_progress` is `in_progress`. A masked or missing one passes."
  @spec name(term()) :: term()
  def name(value), do: shown(value, & &1)

  @doc "A value as a label: `:in_progress` is `In progress`."
  @spec words(term()) :: term()
  def words(value), do: shown(value, &Samen.Catalog.Meaning.humanize/1)

  @doc "A value within a sentence: `:in_progress` is `in progress`."
  @spec lower(term()) :: term()
  def lower(value), do: shown(value, &String.replace(&1, "_", " "))

  defp shown(value, _shape) when value in [nil, ""], do: value
  defp shown(value, shape) when is_atom(value), do: value |> Atom.to_string() |> shown(shape)

  defp shown(value, shape) when is_binary(value) do
    case Samen.Web.Gettext.lgettext(Gettext.get_locale(Samen.Web.Gettext), "names", nil, value, %{}) do
      {:ok, translated} -> translated
      {:default, _same} -> shape.(value)
    end
  end

  defp shown(value, _shape), do: value
end
