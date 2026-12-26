# Puts one large organisation, 200 small ones and 2,000 accounts of the operator into the scratch database of `scripts/scale_report.sh`.
# The rows of the large organisation are copies, made in SQL, of the ones `Driftwood.Seeds` writes; what is in the vault is copied too,
# under the new person, and cannot be read back. The accounts and the first 300 contacts are written by the app and can.
defmodule Scale.Seed do
  @big "b1112d00-0000-4000-8000-000000000001"
  @operator "0f000000-0000-4000-8000-0000000000aa"

  def big, do: @big
  def operator, do: @operator

  defp q!(sql, params \\ []), do: Driftwood.Repo.query!(sql, params, timeout: :infinity, log: false)

  defp step(name, fun) do
    {us, _} = :timer.tc(fun)
    IO.puts("  seed #{String.pad_trailing(name, 28)} #{div(us, 1000)} ms")
  end

  # `n` rows of `table`, each a copy of one of the first 50 rows `where` names, with the columns of `set` computed from `g` (1..n) and the row `s`.
  def copy(table, n, where, set) do
    %{rows: rows} = q!("SELECT attname::text FROM pg_attribute WHERE attrelid = '#{table}'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum")
    cols = List.flatten(rows)
    [] = Map.keys(set) -- cols
    values = Enum.map_join(cols, ", ", &Map.get(set, &1, "s.#{&1}"))

    q!("""
    INSERT INTO #{table} (#{Enum.join(cols, ", ")})
    SELECT #{values} FROM generate_series(1, #{n}) g
    JOIN (SELECT t.*, row_number() OVER () - 1 AS rn, count(*) OVER () AS cnt FROM (SELECT * FROM #{table} WHERE #{where} LIMIT 50) t) s ON s.rn = g % s.cnt
    """)
  end

  # `n` rows from nothing: the columns are the ones of `set`
  def make(table, n, set), do: q!("INSERT INTO #{table} (#{Enum.join(Map.keys(set), ", ")}) SELECT #{Enum.join(Map.values(set), ", ")} FROM generate_series(1, #{n}) g")

  def id(name, g \\ "g"), do: "md5('#{name}' || (#{g}))::uuid"
  def token(name, field), do: "'vt_' || md5('#{name}#{field}' || g)"

  def vault(name, n, field, from) do
    q!("""
    INSERT INTO pii_vault (token, subject_id, vault_name, field_name, ciphertext, label, state, inserted_at, updated_at)
    SELECT #{token(name, field)}, #{id(name)}::text, v.vault_name, v.field_name, v.ciphertext, v.label, 'active', now(), now()
    FROM generate_series(1, #{n}) g, (SELECT * FROM pii_vault WHERE label = '#{from}' LIMIT 1) v
    """)
  end

  # `span` days back, spread over the rows
  def ago(days), do: "now() - (g % #{days * 24}) * interval '1 hour'"

  # the rows of an organisation: `k` is its name in the ids, `size` the number of contacts, the rest in proportion
  def tenant(k, org, size) do
    big = "'#{@big}'::uuid"
    {co, tk, ta, cu} = {div(size, 10), div(size, 2), div(size, 2), div(size, 10)}
    at = fn p, days -> %{"#{p}_org_id" => org, "#{p}_inserted_at" => ago(days), "#{p}_updated_at" => ago(days)} end

    copy("fcm_company", co, "fcm_org_id = #{big}", Map.merge(at.("fcm", 700), %{"fcm_id" => id("co" <> k), "fcm_name" => "'Company ' || md5(g::text)", "fcm_domain" => "'c' || g || '.example.test'"}))

    copy("fpr_person", size, "fpr_org_id = #{big}", Map.merge(at.("fpr", 700), %{
      "fpr_id" => id("pr" <> k), "fpr_display_name" => "'Contact ' || md5(g::text)", "fpr_company_id" => id("co" <> k, "(g - 1) % #{co} + 1"),
      "fpr_full_name" => token("pr" <> k, "full_name"), "fpr_emails" => token("pr" <> k, "emails"), "fpr_phones" => token("pr" <> k, "phones")}))
    for {f, l} <- [{"full_name", "pii_name/full_name"}, {"emails", "pii_email/emails"}, {"phones", "pii_phone/phones"}], do: vault("pr" <> k, size, f, l)

    copy("fop_opportunity", div(size, 4), "fop_org_id = #{big}", Map.merge(at.("fop", 700), %{"fop_id" => id("op" <> k), "fop_name" => "'Deal ' || md5(g::text)", "fop_company_id" => id("co" <> k, "(g - 1) % #{co} + 1"), "fop_close_date" => "(now() + (g % 300 - 200) * interval '1 day')::date"}))

    copy("fsk_ticket", tk, "fsk_org_id = #{big}", Map.merge(at.("fsk", 700), %{"fsk_id" => id("tk" <> k), "fsk_subject" => "'Ticket ' || md5(g::text)", "fsk_external_id" => "NULL",
      "fsk_status" => "(ARRAY['open','pending','resolved','closed','closed','closed'])[g % 6 + 1]", "fsk_breached" => "g % 1000 BETWEEN 1 AND 499", "fsk_sla_breach_at" => "now() + (g % 1000 - 500) * interval '1 hour'",
      "fsk_resolved_at" => "CASE WHEN g % 6 > 1 THEN #{ago(690)} END"}))
    copy("fsc_conversation", tk, "fsc_org_id = #{big}", Map.merge(at.("fsc", 700), %{"fsc_id" => id("cv" <> k), "fsc_ticket_id" => id("tk" <> k)}))
    copy("fsm_message", tk * 2, "fsm_org_id = #{big}", Map.merge(at.("fsm", 700), %{"fsm_id" => id("ms" <> k), "fsm_conversation_id" => id("cv" <> k, "(g - 1) % #{tk} + 1"), "pii_fsm_body" => token("ms" <> k, "body")}))
    vault("ms" <> k, tk * 2, "body", "pii_message/body")

    copy("dwt_task", ta, "dwt_org_id = #{big}", Map.merge(at.("dwt", 700), %{"dwt_id" => id("wt" <> k), "dwt_title" => "'Task ' || md5(g::text)", "dwt_subject_id" => id("pr" <> k, "(g - 1) % #{size} + 1"), "dwt_due_at" => "now() + (g % 400 - 200) * interval '1 day'", "dwt_parent_id" => "NULL"}))
    make("fce_event", div(size, 10), %{"fce_kind" => "'meeting'", "fce_title" => "'Meeting ' || g", "fce_starts_at" => "now() + (g % 9000 - 6000) * interval '1 hour'", "fce_ends_at" => "now() + (g % 9000 - 5999) * interval '1 hour'", "fce_timezone" => "'Etc/UTC'", "fce_id" => id("ev" <> k), "fce_org_id" => org, "fce_inserted_at" => "now()", "fce_updated_at" => "now()"})

    copy("fbc_customer", cu, "fbc_org_id = #{big}", Map.merge(at.("fbc", 700), %{"fbc_id" => id("cu" <> k), "fbc_provider_customer_ref" => "'cus_#{k}_' || g", "pii_fbc_billing_name" => token("cu" <> k, "billing_name"), "pii_fbc_billing_email" => token("cu" <> k, "billing_email")}))
    for {f, l} <- [{"billing_name", "pii_name/billing_name"}, {"billing_email", "pii_email/billing_email"}], do: vault("cu" <> k, cu, f, l)
    copy("fbs_subscription", cu, "fbs_org_id = #{big}", Map.merge(at.("fbs", 700), %{"fbs_id" => id("sb" <> k), "fbs_customer_id" => id("cu" <> k), "fbs_provider_subscription_ref" => "'sub_#{k}_' || g"}))
    copy("fbi_invoice", cu * 5, "fbi_org_id = #{big}", Map.merge(at.("fbi", 700), %{"fbi_id" => id("iv" <> k), "fbi_customer_id" => id("cu" <> k, "(g - 1) % #{cu} + 1"), "fbi_subscription_id" => id("sb" <> k, "(g - 1) % #{cu} + 1"), "fbi_due_date" => "now() + (g % 700 - 680) * interval '1 day'",
      "fbi_status" => "CASE WHEN g % 40 = 0 THEN 'open' ELSE 'paid' END", "fbi_provider_invoice_ref" => "'in_#{k}_' || g"}))
    copy("fbv_subscription_event", div(size, 2), "fbv_org_id = #{big}", Map.merge(at.("fbv", 700), %{"fbv_id" => id("sv" <> k), "fbv_subscription_id" => id("sb" <> k, "(g - 1) % #{cu} + 1"), "fbv_customer_id" => id("cu" <> k, "(g - 1) % #{cu} + 1"), "fbv_occurred_at" => ago(700)}))
    make("fbx_usage_event", size, %{"fbx_metric" => "'loads'", "fbx_quantity" => "1", "fbx_subscription_id" => id("sb" <> k, "(g - 1) % #{cu} + 1"), "fbx_idempotency_key" => id("ux" <> k), "fbx_occurred_at" => ago(60), "fbx_id" => id("ue" <> k), "fbx_org_id" => org, "fbx_inserted_at" => "now()", "fbx_updated_at" => "now()"})
    make("fbu_usage", cu, %{"fbu_metric" => "'loads'", "fbu_quantity" => "g % 100", "fbu_reported_quantity" => "g % 100", "fbu_reported_at" => "now()", "fbu_period_start" => "date_trunc('month', now())", "fbu_period_end" => "date_trunc('month', now()) + interval '1 month'", "fbu_subscription_id" => id("sb" <> k), "fbu_id" => id("uu" <> k), "fbu_org_id" => org, "fbu_inserted_at" => "now()", "fbu_updated_at" => "now()"})

    copy("fms_subscriber", div(size, 4), "fms_org_id = #{big}", Map.merge(at.("fms", 700), %{"fms_id" => id("sc" <> k), "pii_fms_email" => token("sc" <> k, "email")}))
    vault("sc" <> k, div(size, 4), "email", "pii_email/email")
    copy("fmv_consent_event", div(size, 4), "fmv_org_id = #{big}", Map.merge(at.("fmv", 700), %{"fmv_id" => id("ce" <> k), "fmv_subscriber_id" => id("sc" <> k)}))
    copy("fmc_campaign", max(div(size, 1000), 2), "fmc_org_id = #{big}", Map.merge(at.("fmc", 700), %{"fmc_id" => id("cp" <> k), "fmc_name" => "'Campaign ' || g", "fmc_status" => "'sent'"}))
    # all in the first campaign, as one large mailing is
    make("fmn_send", div(size, 4), %{"fmn_status" => "'sent'", "fmn_queued_at" => "now()", "fmn_sent_at" => ago(30), "fmn_subscriber_id" => id("sc" <> k), "fmn_campaign_id" => id("cp" <> k, "1"), "fmn_provider_message_id" => "'pm_#{k}_' || g", "fmn_id" => id("sn" <> k), "fmn_org_id" => org, "fmn_inserted_at" => "now()", "fmn_updated_at" => "now()", "fmn_run" => "1"})
    make("fme_email_event", div(size, 2), %{"fme_event_type" => "CASE WHEN g % 3 = 0 THEN 'opened' ELSE 'delivered' END", "fme_occurred_at" => ago(30), "fme_send_id" => id("sn" <> k, "(g - 1) % #{div(size, 4)} + 1"), "fme_subscriber_id" => id("sc" <> k, "(g - 1) % #{div(size, 4)} + 1"), "fme_id" => id("ee" <> k), "fme_org_id" => org, "fme_inserted_at" => "now()", "fme_updated_at" => "now()"})

    copy("fnt_notification", div(size, 4), "fnt_org_id = #{big}", Map.merge(at.("fnt", 90), %{"fnt_id" => id("nt" <> k), "fnt_recipient_id" => "s.fnt_recipient_id", "pii_fnt_rendered_body" => token("nt" <> k, "rendered_body")}))
    vault("nt" <> k, div(size, 4), "rendered_body", "pii_message/rendered_body")
    make("fae_product_event", size, %{"fae_actor_ref" => "'actor-' || g % 500", "fae_event_name" => "(ARRAY['load.created','load.viewed','quote.sent','login'])[g % 4 + 1]", "fae_event_kind" => "'action'", "fae_occurred_at" => ago(90), "fae_id" => id("pe" <> k), "fae_org_id" => org, "fae_inserted_at" => "now()", "fae_updated_at" => "now()"})
    copy("dwf_workflow", 2, "dwf_org_id = #{big}", Map.merge(at.("dwf", 90), %{"dwf_id" => id("wf" <> k)}))
    make("dru_run", div(size, 2), %{"dru_workflow_id" => id("wf" <> k, "g % 2 + 1"), "dru_dispatch_key" => "'run_#{k}_' || g", "dru_trigger_kind" => "'manual'", "dru_depth" => "0", "dru_outcome" => "'[]'", "dru_started_at" => ago(90), "dru_finished_at" => ago(90), "dru_duration_ms" => "40",
      "dru_state" => "CASE WHEN g % 20 = 0 THEN 'failed' ELSE 'succeeded' END", "dru_step_seq" => "0", "dru_id" => id("rn" <> k), "dru_org_id" => org, "dru_inserted_at" => ago(90), "dru_updated_at" => ago(90)})
  end

  def run(size) do
    step("the app's own seed", fn -> Driftwood.Seeds.dev_seed() end)
    q!("SET session_replication_role = DEFAULT")

    step("300 contacts by the app", fn ->
      1..300
      |> Task.async_stream(fn i ->
        Samen.Scopes.Crm.Person
        |> Ash.Changeset.for_create(:create, %{org_id: @big, display_name: "AAA #{String.pad_leading("#{i}", 4, "0")}", full_name: %{first: "Ada", last: "Number#{i}"}, emails: [%{address: "ada#{i}@example.test", label: "work"}]}, authorize?: false)
        |> Ash.create!()
      end, max_concurrency: 8, timeout: :infinity)
      |> Stream.run()
    end)

    step("the large organisation", fn -> tenant("B", "'#{@big}'::uuid", size) end)

    step("200 small organisations", fn ->
      # one statement for all: the organisation goes by the number of the row
      tenant("S", "md5('org' || (g % 200 + 1))::uuid", 200 * 40)
    end)

    step("2,000 accounts by the app", fn ->
      agent = Samen.Scopes.Support.Agent |> Ash.Query.filter_input(%{"org_id" => @operator}) |> Ash.Query.limit(1) |> Ash.read_one!(authorize?: false)

      1..2000
      |> Task.async_stream(fn i ->
        tenant = :crypto.hash(:md5, "org#{i}") |> Ecto.UUID.load() |> elem(1)
        Driftwood.OperatorSeeds.seed_account(%{tenant_org_id: tenant, name: "Account #{String.pad_leading("#{i}", 4, "0")}", mrr: 10_000 + i, health: if(rem(i, 10) == 0, do: :at_risk, else: :healthy), admin: {"Ada", "Admin#{i}", "admin#{i}@example.test"}}, agent)
      end, max_concurrency: 8, timeout: :infinity)
      |> Stream.run()
    end)

    step("invoices of the accounts", fn ->
      copy("fbi_invoice", 24_000, "fbi_org_id = '#{@operator}'", %{"fbi_id" => id("ivO"), "fbi_status" => "'paid'", "fbi_provider_invoice_ref" => "NULL", "fbi_due_date" => "now() - (g % 700) * interval '1 day'"})
    end)

    step("the audit and the queue", fn ->
      Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(Driftwood.Repo, Date.utc_today(), 2)
      make("aud_event", size * 2, %{"aud_event_type" => "(ARRAY['record.updated','reveal.used','login'])[g % 3 + 1]", "aud_subject_id" => id("prB", "(g - 1) % #{size} + 1") <> "::text", "aud_actor_id" => id("us", "g % 50") <> "::text", "aud_occurred_at" => ago(150)})
      make("rvl_reveal_audit", div(size, 4), %{"rvl_id" => id("ra"), "rvl_event" => "'revealed'", "rvl_subject_id" => id("prB", "(g - 1) % #{size} + 1") <> "::text", "rvl_actor_id" => "'a' || g % 50", "rvl_recorded_at" => ago(150)})
      make("whk_event", div(size, 4), %{"whk_provider" => "'stripe'", "whk_event_id" => "'evt_' || g", "whk_kind" => "'invoice.paid'", "whk_domain" => "'billing'", "whk_occurred_at" => ago(90), "whk_status" => "CASE WHEN g % 500 = 0 THEN 'failed' ELSE 'processed' END", "whk_inserted_at" => ago(90)})
      make("dlv_email_event", div(size, 4), %{"dlv_id" => id("de"), "dlv_provider" => "'postmark'", "dlv_provider_event_id" => "'e' || g", "dlv_kind" => "'delivered'", "dlv_send_id" => id("snB"), "dlv_org_id" => "'#{@big}'::uuid", "dlv_subscriber_id" => id("scB"), "dlv_occurred_at" => ago(30), "dlv_inserted_at" => ago(30)})
      make("oban_jobs", div(size, 4), %{"state" => "'completed'", "queue" => "'automation'", "worker" => "'Samen.Automation.RunWorker'", "args" => "jsonb_build_object('n', g)", "attempt" => "1", "completed_at" => ago(6), "attempted_at" => ago(6)})
    end)

    step("5,000 links of the chain", fn ->
      for i <- 1..5000, do: Samen.AuditChain.append(%{org_id: @big, event_type: "record.updated", subject_id: "s#{i}", actor_id: "a"}, repo: Driftwood.Repo)
    end)

    step("statistics", fn -> q!("VACUUM ANALYZE") end)
  end
end
