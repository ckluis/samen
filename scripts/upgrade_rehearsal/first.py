"""The first leg: an app as `mix samen.gen.app --deploy` of v0.1.0 made it, with data in every table, taken to this tree by the steps
of docs/upgrade/from-v0.1.0.md. Each function below is one step of the guide and does what the step says, in the guide's order."""
import json
import os
import re
import shutil

import books
import suites
from lib import (HERE, NO_LANE, PASSWORD, SCHEMA_STATUS, SECRET, App, Fail, Release, Visitor, Web, archive, chain_intact, check, confirmed, lost, own_registry, release_lines, replace, reserve, sh, statement, the_guide)

REV = "v0.1.0"
APP, MODULE = "ledgerly", "Ledgerly"
A, B, OP = "a0000000-0000-4000-8000-000000000001", "b0000000-0000-4000-8000-000000000002", "0f000000-0000-4000-8000-0000000000aa"
ROUTER, CONFIG, RUNTIME, MAIN, KEY_PLUG = "lib/ledgerly_web/router.ex", "config/config.exs", "config/runtime.exs", "lib/ledgerly/application.ex", "lib/ledgerly_web/api/key_auth_plug.ex"
# abbrevs of the resources the scopes gained (B3, C2)
NEW_NAMES = {"lgx": "Billing.UsageEvent", "loc": "Operator.Credential", "lot": "Operator.AuthToken", "los": "Operator.Session", "loi": "Operator.UserIdentity",
             "lof": "Operator.LoginFailure", "lpx": "Operator.UsageEvent", "lqt": "Operator.CsatSurveyToken", "lta": "Tags.Tag", "ltg": "Tags.Tagging"}

# steps this app has nothing to do for, with the reason
NOT_HERE = {
    "A1": "the app comes from the generator and is not changed before the first step", "A3": "done in `upgrade`: the app is copied beside the new tree", "A5": "done in `upgrade`, before the first step",
    "A10": "a web app has its development key store in the project already", "B5": "the app does not record sessions", "B6": "the app has no agent",
    "B10": "the app names neither dns_cluster nor libcluster", "B11": "every setting of the step is optional", "B14": "no code of the app's own signs people up", "B15": "the app has no identity provider",
    "B17": "the app has no sidebar of its own", "B26": "no code of the app's own opens an account", "C1": "checked in `upgrade`: the gap is empty after the migrations",
    "C3": "the money columns and the histories of the CMS come with C2", "C8": "every migration runs in `upgrade`",
    "C10": "the app does not mount the AI domain", "C12": "comes with C2", "D2": "the app has no live session of its own", "D4": "the app has no auth gate of its own", "D6": "no code of the app's own writes API keys",
    "D9": "no code of the app's own pins the organisation", "D10": "no code of the app's own writes identity", "D11": "no code of the app's own takes these actions",
    "D13": "no code of the app's own asks for a role", "D14": "the app calls none of these helpers", "D15": "no code of the app's own reads files", "D16": "no code of the app's own reads notifications",
    "D17": "no code of the app's own makes these writes", "D19": "no filter of the app's own names a protected field", "D20": "the answers are the framework's; no code to change",
    "D21": "the operator mounts come with B20", "D25": "the settings routes come with B27", "D27": "the app has no agent", "D31": "nothing to do before D33", "D32": "the app declares no field of its own",
    "D35": "says what a new app has", "D36": "this rehearsal is the step", "D41": "the master key is not changed", "D44": "Amazon's key service is not used", "D45": "the settings routes come with B27",
    "D46": "the app does not mount Marketing", "D47": "no code of the app's own writes the framework's records, and its contacts come with C2",
    "D48": "no code of the app's own names another record", "D49": "the app makes no AI calls",
    "D50": "in the second leg", "D51": "in the second leg", "D52": "in the second leg", "D53": "in the second leg", "D54": "in the second leg", "D55": "in the second leg",
    "D56": "no code of either app builds an actor of its own, sends, or shows a mailbox",
    "D57": "the app wants no workflows; the generator probe adds them to a new app",
    "D58": "no workflow of either app escalates; samen_core/test/automation/escalation_steps_test.exs converts one",
    "D60": "the app does not mount Marketing",
    "D61": "the app does not mount Outreach",
    "D62": "the app does not mount Outreach; samen_core/test/crm/sequence_migration_test.exs runs its migration both ways",
    "D63": "the app does not mount the AI domain",
    "D65": "the app does not mount Outreach",
    "D85": "done as A4",
    "D86": "the rehearsal follows this tree, not a tag; samen_core/priv/gen_app_tag_probe.exs compiles an app from one",
    "D87": "comes with D86; the same probe builds from the lines of the Dockerfile",
    "D96": "a person's choice; the app switches nothing off",
    "D94": "no code of the app's own passes one of the fields",
    "D98": "in the migration of D99; the app writes to nobody and has no AI domain",
}


class Steps:
    def __init__(self, app, ref, tree, db_env, role, old):
        self.a, self.ref, self.tree, self.db_env, self.role, self.old = app, ref, tree, db_env, role, old

    def copy(self, *paths):
        for p in paths:
            self.a.write(p, self.ref.read(p))

    def tasks(self, *names):
        self.copy(*["lib/mix/tasks/ledgerly.%s.ex" % n for n in names])

    def mix(self, *args):
        return sh(["mix", *args], cwd=self.a.path, env=self.db_env)[1]

    def both(self, text):
        self.a.append("config/dev.exs", text)
        self.a.append("config/test.exs", text)

    # ── A, B: config and what stops the app compiling ──
    def A2(self):
        self.a.sub("mix.exs", 'elixir: "~> 1.18"', 'elixir: ">= 1.20.4"')
        self.a.sub("mix.exs", '{:bandit, "~> 1.0"}', '{:bandit, "~> 1.14 and >= 1.14.1"}')
        self.copy("Dockerfile")

    def A6(self):
        for old, new in (('{:phoenix, "~> 1.7"}', '{:ash, "~> 3.43"},\n      {:phoenix, "~> 1.7 and >= 1.8.18"}'), ('{:phoenix_live_view, "~> 1.0"}', '{:phoenix_live_view, "~> 1.0 and >= 1.2.17"}'),
                         ('{:phoenix_html, "~> 4.1"}', '{:phoenix_html, "~> 4.1 and >= 4.4.0"}')):
            self.a.sub("mix.exs", old, new)
        self.mix("deps.unlock", *"ash ash_postgres ash_sql ash_json_api spark".split())
        self.mix("deps.get")
        locked = self.a.read("mix.lock")   # the guide: leave out a name the app does not lock
        self.mix("deps.update", *[d for d in "ash ash_postgres ash_sql ash_json_api spark yaml_elixir db_connection plug phoenix_html phoenix phoenix_live_view assent bandit decimal hpax mint postgrex ash_phoenix".split() if '"%s": {' % d in locked])

    def A7(self):
        self.both('config :ash, keyset_signing_secret: "ledgerly_local_dogfood_keyset_signing_secret_at_least_32_bytes"\n')

    def A8(self):
        line = re.search(r'  secret_key_base: "[^"]+",\n', self.a.read(CONFIG))
        self.a.sub(CONFIG, line.group(0) if line else "secret_key_base:", "")
        self.both('config :ledgerly, LedgerlyWeb.Endpoint, secret_key_base: "%s"\n' % ("ledgerly_local_dogfood_secret_key_base_" + "0" * 33))
        self.a.sub(RUNTIME, "  host =\n", '  config :ash,\n    keyset_signing_secret: :crypto.mac(:hmac, :sha256, secret_key_base, "ash keyset signing")\n\n  host =\n')
        self.a.sub(MAIN, "  def start(_type, _args) do\n", "  def start(_type, _args) do\n    Samen.Web.TenantGate.assert_prod_armed!(:ledgerly)\n")

    def A9(self):
        self.a.sub(MAIN, "assert_prod_armed!(:ledgerly)\n", "assert_prod_armed!(:ledgerly)\n    Samen.Kms.assert_prod_adapter_ready!()\n")

    def B1(self):
        self.a.sub(CONFIG, "config :samen_core, :ash_domains, [", "config :samen_core, :host_domains, [")

    def B2(self):
        self.a.sub(CONFIG, "config :ash, disable_async?: true", "config :ash, default_string_length_count: :codepoints\n\nconfig :ash, disable_async?: true")

    def B3(self):
        self.a.sub("lib/ledgerly/billing.ex", 'subscription_event: "lgv"', 'subscription_event: "lgv",\n      usage_event: "lgx"')
        for old, new in (('invitation: "lon"', '\n      credential: "loc",\n      auth_token: "lot",\n      session: "los",\n      user_identity: "loi",\n      login_failure: "lof"'),
                         ('subscription_event: "lpv"', '\n      usage_event: "lpx"'), ('csat: "lqs"', '\n      csat_survey_token: "lqt"')):
            self.a.sub("lib/ledgerly/operator.ex", old, old + "," + new)
        reserve(self.tree, APP, {a: "Ledgerly." + owner for a, owner in {**NEW_NAMES, **suites.NEW_NAMES}.items()}, app=self.a)

    def B4(self):
        p = "lib/ledgerly/vertical.ex"
        old = self.a.between(p, "      argument(:actor_id", "      end)\n") + "      end)\n"
        self.a.sub(p, old, "      argument(:subject_id, :string, allow_nil?: false)\n\n      run({Samen.Reveal.GrantProbe, label: :secret})\n")
        self.a.sub(p, "authorize_if(always())", "authorize_if(actor_present())")

    def B7(self):
        self.a.sub(MAIN, "{Oban, Application.fetch_env!(:samen_core, Oban)}", "{Oban, Samen.Jobs.install_defaults(Application.fetch_env!(:samen_core, Oban))}")
        self.a.sub(CONFIG, self.a.between(CONFIG, "  queues: [", "  ],\n") + "  ],\n", "")

    def B8(self):
        self.a.sub(RUNTIME, "  config :ledgerly, Ledgerly.Repo,\n", '  direct_url = System.get_env("DATABASE_DIRECT_URL")\n\n  config :ledgerly, Ledgerly.Repo,\n')
        self.a.sub(RUNTIME, "ssl: [verify: :verify_none]", 'ssl: Samen.Deploy.db_ssl_opts([{"DATABASE_URL", database_url}, {"DATABASE_DIRECT_URL", direct_url}])')

    def B9(self):
        self.a.append("config/prod.exs", "config :ledgerly, secure_session_cookie: true\n")
        self.a.sub("lib/ledgerly_web/endpoint.ex", 'same_site: "Lax"', 'same_site: "Lax",\n    secure: Application.compile_env(:ledgerly, :secure_session_cookie, false)')
        self.a.sub(CONFIG, 'import_config "', "config :phoenix, :filter_parameters, {:keep, ~w(id org org_id page per_page limit cursor after before sort sort_by order dir)}\nconfig :opentelemetry, traces_exporter: :none\n\nimport_config \"")

    def B12(self):
        self.both("config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Samen.Delivery.LocalSink\nconfig :samen_web, dev_mailbox: true\n")
        self.a.sub(ROUTER, "    samen_session_routes()\n", "    samen_session_routes()\n    samen_dev_mailbox_routes()\n")
        self.a.sub(MAIN, "assert_prod_adapter_ready!()\n", "assert_prod_adapter_ready!()\n    Samen.Delivery.ProdGuard.assert_prod_ready!()\n")

    def B27(self):
        self.a.sub(ROUTER, "  pipeline :browser do\n", "  @current_org_labels %{authn: {:app_env, :ledgerly, :auth_required?}, identity_namespace: Ledgerly.Operator}\n\n  pipeline :browser do\n")
        self.a.sub(CONFIG, 'import_config "', 'config :ledgerly, auth_required?: config_env() == :prod\n\nimport_config "')
        self.a.sub(ROUTER, "    samen_dev_mailbox_routes()\n", """    samen_dev_mailbox_routes()
    samen_auth_routes(namespace: Ledgerly.Operator, repo: Ledgerly.Repo, labels: %{tenant_landing: "/home"})
    samen_onboarding_routes(Ledgerly.Operator, repo: Ledgerly.Repo, labels: @current_org_labels)
    samen_home_routes(Ledgerly.Operator, repo: Ledgerly.Repo, labels: @current_org_labels)
    samen_settings_routes(:settings, Ledgerly.Operator, repo: Ledgerly.Repo, labels: @current_org_labels, spine_totp: true, spine_sessions: true)
""")
        self.tasks("account.connect")

    def B13(self):
        p = "lib/ledgerly_web/page_controller.ex"
        self.a.sub(p, self.a.between(p, "  def index(", "  def healthz("), '  def index(conn, _params) do\n    Samen.Web.Home.RootPage.render(conn, name: "Ledgerly", namespace: Ledgerly.Operator, repo: Ledgerly.Repo)\n  end\n\n')
        # the scripts of the framework's pages and the body reader: the endpoint of the reference app, without its new salt
        self.a.write("lib/ledgerly_web/endpoint.ex", replace(self.ref.read("lib/ledgerly_web/endpoint.ex"), '    encryption_salt: "ledgerly_sess_enc",\n', "", "endpoint.ex"))

    def B16(self):
        self.a.sub("mix.exs", '{:samen_web, path: "../samen_web"},', '{:samen_web, path: "../samen_web"},\n      {:samen_postmark, path: "../samen_postmark"},')
        self.mix("deps.get")
        mail = self.ref.between(RUNTIME, "  config :samen_core, Samen.Delivery.AuthMailer, base_url", "  # --- endpoint (PORT)")
        self.a.sub(RUNTIME, "  port = String.to_integer", mail + "\n  port = String.to_integer")
        self.a.append("config/test.exs", "config :samen_core, Samen.Delivery.AuthMailer, async: false\n")

    def B18(self):
        self.a.sub(RUNTIME, "  config :samen_core, :kms_adapter,", "  config :samen_core, :kms_key_backup_retention_days, 35\n  config :samen_core, :kms_adapter,")

    def B19(self):
        self.tasks("account.create", "account.password", "demo.account")
        self.a.sub("mix.exs", "  defp aliases, do: []", '  defp aliases, do: [setup: ["ecto.create", "ecto.migrate", "ledgerly.demo.account --setup"]]')

    def B20(self):
        authority = "{Samen.Web.Operator.Authz, :operator_org_member_role, [:ledgerly, Ledgerly.Operator]}"
        self.a.sub(CONFIG, "config :ledgerly, :operator_org_id,", "config :ledgerly, :operator_authority, %s\nconfig :ledgerly, :operator_org_id," % authority)
        self.a.sub(ROUTER, "  pipeline :browser do\n", "  pipeline :operator do\n    plug(Samen.Web.AuthGate, otp_app: :ledgerly, namespace: Ledgerly.Operator)\n  end\n\n  pipeline :browser do\n")
        s = self.a.read(ROUTER)
        k = s.rindex("    pipe_through(:browser)", 0, s.index("    samen_operator_routes(Ledgerly.Operator,"))
        s = s[:k] + s[k:].replace("pipe_through(:browser)", "pipe_through([:browser, :operator])", 1)
        self.a.write(ROUTER, replace(s, "        operator_workspace:", "        operator_authority: %s,\n        identity_namespace: Ledgerly.Operator,\n        operator_workspace:" % authority, ROUTER))
        self.tasks("operator.create")

    def B21(self):
        self.tasks("kms.report", "kms.accept_lost_keys", "kms.reshred")
        index = "index(:pii_vault, [:subject_id], where: \"state = 'key_lost'\", name: :pii_vault_key_lost_index, concurrently: true)"
        self.a.migration("20261201090000", "pii_vault_key_lost_index", "create_if_not_exists(%s)" % index, "drop_if_exists(%s)" % index, attrs="  @disable_ddl_transaction true\n  @disable_migration_lock true\n")

    def B22(self):
        self.tasks("member.add")

    def B23(self):
        self.copy("lib/ledgerly/release.ex", "docs/runbooks/deploy.md")

    def B24(self):
        self.tasks("kms.bind")
        self.a.write("priv/repo/migrations/20261201090100_kms_store_binding.exs", self.ref.read("priv/repo/migrations/20260705010250_kms_store_binding.exs"))

    def B25(self):
        self.a.sub(ROUTER, "    samen_dev_mailbox_routes()\n", "    samen_dev_mailbox_routes()\n    samen_records_routes(:records, Ledgerly.Vertical, resource: Ledgerly.Vertical.Record, repo: Ledgerly.Repo, labels: @current_org_labels)\n")
        self.a.sub("lib/ledgerly/vertical.ex", '    abbrev: "ldr"\n', '    abbrev: "ldr",\n    keyset_sort: :inserted_at\n')

    # ── C: migrations ──
    REFERENCE = """20260720010000 20260721020000 20260721030000 20260721040000 20260721050000 20260721060000 20260721070000 20260721080000
        20260722010000 20260722020000 20260722030000 20260722120000 20260723091000 20260729210000 20260729250000 20260729280000 20260729310000 20260807040100 20260925110000
        20260926100000 20261005100000 20261114120000 20261201200000 20261201300000 20261210100000 20260729120000 20260729140000"""
    # driftwood's abbrev of each resource, and ours
    ABBREVS = dict(zip("fbc fbs fbp fbr fbi fby fbu fbe fbv fbx dpc dps dpp dpr dpi dpy dpu dpe dpv dpx dqk dqc dqm dqg dql dqn dqs dco fnt fnp ffl fsh fwh fff doo dou dom dor dok don doc dot dos doi dol ftt tft".split(),
                       "lgc lgs lgl lgp lgi lgy lgu lge lgv lgx lpc lps lpp lpr lpi lpy lpu lpe lpv lpx lqk lqc lqm lqg lql lqn lqs lqt lnt lnp lfl lsh lwh lff loo lou lom lor lok lon loc lot los loi lof lta ltg".split()))

    def C2(self):
        d = self.tree + "/driftwood/priv/repo/migrations/"
        names = {f.split("_")[0]: f for f in os.listdir(d)}
        for stamp in self.REFERENCE.split():
            with open(d + names[stamp], encoding="utf-8") as f:
                text = f.read()
            # the block of a scope this app does not mount
            text = re.sub(r"    # ---- CRM Opportunity.*?(?=    # ----|\n  end\n)", "", text, flags=re.S)
            # an abbrev also stands inside a longer name: pii_doc_…, los_session_dos_credential_id_fkey
            text = re.sub(r"(?:\b|(?<=_))(%s)(?=_|\b)" % "|".join(self.ABBREVS), lambda m: self.ABBREVS[m.group(1)], text).replace("Driftwood.", "Ledgerly.")
            self.a.write("priv/repo/migrations/" + names[stamp], text)
        renames = []
        for abbrevs in (("lgc", "lgl", "lgp", "lgs", "lgi"), ("lpc", "lpp", "lpr", "lps", "lpi")):
            for x, thing in zip(abbrevs, ("customer", "plan", "price", "subscription", "invoice")):
                renames.append((x + "_" + thing, "%s_stripe_%s_id" % (x, thing), "%s_provider_%s_ref" % (x, thing)))
        for x in ("lgy", "lpy"):
            renames.append((x + "_payment", x + "_stripe_payment_intent_id", x + "_provider_payment_ref"))
        line = 'execute("ALTER TABLE %s RENAME COLUMN %s TO %s")'
        self.a.migration("20261201090200", "billing_provider_refs", "\n    ".join(line % r for r in renames), "\n    ".join(line % (t, new, old) for t, old, new in renames))
        self.a.write("lib/ledgerly/tags.ex", 'defmodule Ledgerly.Tags do\n  @moduledoc "Labels on tickets."\n  use Ash.Domain, validate_config_inclusion?: false\n\n  use Samen.Scopes.Tags, otp_app: :ledgerly, repo: Ledgerly.Repo, namespace: Ledgerly.Tags, abbrevs: %{tag: "lta", tagging: "ltg"}\nend\n')
        s = self.a.read(CONFIG)
        self.a.write(CONFIG, re.sub(r"(?m)^( +)Ledgerly\.Primitives,\n", r"\1Ledgerly.Primitives,\n\1Ledgerly.Tags,\n", s, count=2))
        suites.mount(self.a, self.tree)

    def C4(self):
        self.mix("samen.gen.reveal_requests", "--no-approvals", "--timestamp", "20261201100000")
        self.mix("ecto.migrate")

    def C5(self):
        self.mix("samen.gen.indexes", "--timestamp", "20261201100010")

    def C6(self):
        self.mix("samen.gen.api_key_digest_unique", "--timestamp", "20261201100020")
        self.mix("samen.gen.csat_token_digest_unique", "--timestamp", "20261201100030")

    def C7(self):
        self.mix("samen.gen.api_key_scopes", "--timestamp", "20261201100040")

    def C11(self):
        call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :ledgerly, repo: Ledgerly.Repo)"
        self.a.migration("20261215100000", "samen_kernel", call % ("up", 1), call % ("down", 0))
        self.a.sub(MAIN, "    Supervisor.start_link(repo_children ++ web_children, opts)\n", "    Supervisor.start_link(repo_children ++ web_children, opts)\n    |> Samen.Schema.Status.checked(Ledgerly.Repo, Application.get_env(:ledgerly, :start_repo?, true))\n")
        self.a.append("config/prod.exs", 'config :ledgerly, :aud_event_app_role, "%s"\n' % self.role)

    # ── D: code ──
    def D1(self):
        self.a.sub(ROUTER, "    plug(:protect_from_forgery)\n", "    plug(:protect_from_forgery)\n    plug(Samen.Web.SecureHeaders)\n")

    def D3(self):
        self.a.sub(ROUTER, "samen_module_routes(:billing, Ledgerly.Billing, repo: Ledgerly.Repo)", "samen_module_routes(:billing, Ledgerly.Billing, repo: Ledgerly.Repo, labels: @current_org_labels)")
        self.a.sub(ROUTER, "labels: %{pubsub: Ledgerly.PubSub}", "labels: Map.put(@current_org_labels, :pubsub, Ledgerly.PubSub)")

    def D5(self):
        self.a.write(KEY_PLUG, self.ref.read(KEY_PLUG).replace("Samen.Scopes.Identity.", "Ledgerly.Operator."))

    def D7(self):
        p = "lib/ledgerly_web/page_controller.ex"
        s = self.a.read(p)
        i = s.index("    case Samen.Web.Readiness.check(")
        j = s.index("    end\n", s.index("send_resp(conn, 503", i)) + 8
        self.a.write(p, s[:i] + "    {status, body} = Samen.Web.Readiness.report(repo: Ledgerly.Repo)\n    send_resp(conn, status, body)\n" + s[j:])

    def D8(self):
        self.tasks("seed")

    def D12(self):
        self.a.append(CONFIG, "config :samen_core, Samen.Identity.ActiveMember, membership: Ledgerly.Operator.Membership\n")

    def D18(self):
        self.a.sub(ROUTER, "  forward(", '  forward("/api/help", Samen.Api.Help.Endpoint,\n    router: LedgerlyWeb.Api.Router,\n    key_auth: LedgerlyWeb.Api.KeyAuthPlug\n  )\n\n  forward(')

    def D22(self):
        self.a.sub(ROUTER, "    samen_session_routes()", "    samen_session_routes(namespace: Ledgerly.Operator, repo: Ledgerly.Repo, labels: @current_org_labels)")

    def D23(self):
        self.copy("lib/ledgerly_web/api/endpoint.ex")

    def D24(self):
        end = "    key_auth: LedgerlyWeb.Api.KeyAuthPlug\n  )\n"
        self.a.sub(ROUTER, end, end + "\n  samen_mcp_route(router: LedgerlyWeb.Api.Router, key_auth: LedgerlyWeb.Api.KeyAuthPlug)\n")

    def D26(self):
        p = "lib/ledgerly/vertical.ex"
        self.a.sub(p, "vault(:pii_secret)", "vault(:pii_sensitive)")
        self.a.sub(p, "pii_attribute(:secret, :string, vault: :pii_secret)", "pii_attribute(:secret, :string, vault: :pii_sensitive)")

    def D28(self):
        self.copy("ci.sh")
        call = "      Samen.Factory.create!(\n"
        self.a.sub("lib/ledgerly/seeds.ex", call, "      # authz-scope: sample rows for the one seed organisation, written before any user exists\n" + call)
        self.a.append(CONFIG, self.ref.between(CONFIG, "config :samen_core, :public_routes", "}\n") + "}\n")

    def D30(self):
        self.a.append(CONFIG, "config :samen_core, :repo, Ledgerly.Repo\n")

    def D33(self):
        s = re.sub(r"(?m)^( +)Ledgerly\.Primitives,\n", r"\1Samen.Scopes.Primitives,\n\1Samen.Scopes.Identity,\n", self.a.read(CONFIG), count=2)
        s = s.replace("Ledgerly.Primitives.", "Samen.Scopes.Primitives.").replace("membership: Ledgerly.Operator.Membership", "membership: Samen.Scopes.Identity.Membership")
        self.a.write(CONFIG, s + """
config :samen_core, Samen.Scopes.Primitives,
  adopted_from: Ledgerly.Primitives,
  prefixes: [notification: "lnt", notification_preference: "lnp", file: "lfl", search_index: "lsh", webhook: "lwh", feature_flag: "lff"]

config :samen_core, Samen.Scopes.Identity,
  adopted_from: Ledgerly.Operator,
  prefixes: [
    org: "loo", user: "lou", membership: "lom", role: "lor", api_key: "lok", invitation: "lon",
    credential: "loc", auth_token: "lot", session: "los", user_identity: "loi", login_failure: "lof"
  ]
""")
        self.a.remove("lib/ledgerly/primitives.ex")

    def D34(self):
        p = "lib/ledgerly/operator.ex"
        s = self.a.read(p)
        i = s.index("  use Samen.Scopes.Identity,")
        self.a.write(p, s[:i] + s[s.index("  use ", i + 5):])
        for name in ("User", "Membership", "ApiKey"):
            self.a.sub("test/support/api_case.ex", "Ledgerly.Operator.%s\n" % name, "Samen.Scopes.Identity.%s\n" % name)
        self.copy(KEY_PLUG)
        call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :ledgerly, repo: Ledgerly.Repo)"
        self.a.migration("20261224100000", "samen_suites", call % ("up", 3), call % ("down", 1))

    def D80(self):
        """The subscription that is in both books moves on the development copy; in production it is part of the day of `books.Day`."""
        self.books = books.Edits(self.a, self.mix)
        self.books.D80()
        self.mix("ecto.migrate")
        self.mix("samen.catalog.dump", "--output", "schema.dict.json")
        command = ("samen.billing.platform_rows", "--operator", "Ledgerly.Operator", "--billing", "Ledgerly.Billing")
        self.mix(*command, "--apply", "--count", books.to_move(self.mix(*command)))

    def D81(self):
        self.books.D81()

    def D82(self):
        """The dry run on the copy, the migration there and the way back; in production it is the day of `books.Day`."""
        said = self.mix("samen.schema.status")
        check("the dry run says what moves", "move into" in said, said)
        self.mix("ecto.migrate")
        self.mix("ecto.rollback")
        self.mix("ecto.migrate")
        self.mix("samen.catalog.dump", "--output", "schema.dict.json")

    def D83(self):
        """Read on the development copy; `books.Day` reads it in production and checks what it says."""
        check("the command lists the key that names the operator's domain", "to look at" in self.mix("samen.api_keys.reach"))

    def D90(self):
        suites.move(self.a, "Tags", [("tag", "lta"), ("tagging", "ltg")])

    def D91(self):
        suites.move(self.a, "Crm", suites.prefixes("Crm"))

    def D92(self):
        for scope in ("Cms", "Chat"):
            suites.move(self.a, scope, suites.prefixes(scope))

    def D93(self):
        """Documents, which the app never had. One migration does D90 to D93, as the guide allows."""
        suites.listed(self.a, "Samen.Scopes.Chat", "Samen.Scopes.Docs")
        call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :ledgerly, repo: Ledgerly.Repo)"
        # the app is at version 10 since D99
        self.a.migration("20261231120000", "more_suites", call % ("up", 10), call % ("down", 10))
        said = self.mix("samen.schema.status")
        check("the dry run names each suite that moves, and what its tables are called", all("names of Samen.Scopes.%s: adopted from Ledgerly.%s" % (s, s) in said for s in ("Tags", "Crm", "Cms", "Chat")) and "RESULT: the migration would succeed" in said, said)
        for command in ("ecto.migrate", "ecto.rollback", "ecto.migrate"):
            self.mix(command)
        check("the schema is at version 10", "installed at version 10" in self.mix("samen.schema.status"))
        self.mix("samen.catalog.dump", "--output", "schema.dict.json")

    def D95(self):
        key = "  plug(LedgerlyWeb.Api.KeyAuthPlug)\n"
        self.a.sub("lib/ledgerly_web/api/endpoint.ex", key, key + "  plug(Samen.Api.SuiteGate, router: LedgerlyWeb.Api.Router)\n")
        said = self.mix("samen.suites", "--plan", "off", "billing")
        check("the command says what stops without Billing", "its pages answer 404" in said and "the operator organisation goes on with it" in said, said)

    def D97(self):
        """The app has no page, job or tool of its own about a suite; the check says so."""
        check("whatever the app serves of a suite asks for it", "OK" in self.mix("samen.verify.suite_gates"))

    def D99(self):
        """The dry run prints the statement of every index that is missing; the way back takes them out."""
        self.books.D99()
        indexes = lambda: self.mix("samen.schema.status").count("CREATE INDEX CONCURRENTLY")   # noqa: E731
        check("the dry run names the indexes to build", indexes() == 5, indexes())
        for command, left in (("ecto.migrate", 0), ("ecto.rollback", 5), ("ecto.migrate", 0)):
            self.mix(command)
            check("the indexes after " + command, indexes() == left, indexes())

    def D40(self):
        self.tasks("kms.after_restore", "kms.erasure_list")

    def A4(self):
        """Is D85."""
        own_registry(self.tree, self.old, self.a)

    def D64(self):
        """The generated record asked for no role."""
        check("the step names the app's own table", "Ledgerly.Vertical.Record" in "".join(x for x in self.mix("samen.verify.resources").splitlines() if "role —" in x))
        p, floor = "lib/ledgerly/vertical.ex", "forbid_unless({Samen.Policy.RoleAtLeast, role: :%s})\n      "
        one = "    policy action_type([%s]) do\n      %sauthorize_if(Samen.Policy.OrgScope)\n    end\n"
        self.a.sub(p, one % (":read, :create, :update, :destroy", ""), one % (":read", floor % "viewer") + "\n" + one % (":create, :update, :destroy", floor % "member"))
        self.a.sub(p, "    policy action(:reveal_ldr) do\n      ", "    policy action(:reveal_ldr) do\n      " + floor % "member")
        self.mix("samen.verify.resources", "--role-floors")

    def D70(self):
        self.mix("ecto.migrate")
        self.mix("samen.catalog.dump", "--output", "schema.dict.json")
        self.mix("samen.verify.catalog_meaning", "--shrink")
        self.mix("samen.verify.openapi", "--router", "LedgerlyWeb.Api.Router", "--version", "v1", "--update")

    def tests(self):
        """E4: the shared sandbox and the test database."""
        for p in ("test/support/api_case.ex", "test/support/data_case.ex"):
            self.a.sub(p, "    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Ledgerly.Repo)\n    Ecto.Adapters.SQL.Sandbox.mode(Ledgerly.Repo, {:shared, self()})\n", "    Samen.TestSandbox.shared!(Ledgerly.Repo)\n")
        self.a.sub("test/test_helper.exs", "_ = Ecto.Adapters.Postgres.storage_down(Repo.config())\n:ok = Ecto.Adapters.Postgres.storage_up(Repo.config())\n", ":ok = Samen.TestDb.reset!(Repo.config())\n")

    def C9(self):
        self.mix("samen.verify.catalog_meaning", "--init")

    # ── the managed key store, a release of its own at the end ──
    def D42(self):
        self.a.migration("20261224110000", "kms_store", "Samen.Kms.StoreSchema.up(__MODULE__, version: 2)", "Samen.Kms.StoreSchema.down(__MODULE__, version: 0)")
        self.a.append(CONFIG, "config :samen_core, :kms_adapter, Samen.Kms.DatabaseBacked\n")
        self.a.sub(RUNTIME, "  config :samen_core, :kms_adapter, Samen.Kms.FileBacked", "  config :samen_core, :kms_adapter, Samen.Kms.DatabaseBacked")

    def D43(self):
        """The way back is run from the same release (`managed`)."""


# D30, D33 and D34 come after the generators of C: those read the app's own modules
ORDER = ("A2 A4 A6 A7 A8 A9 B1 B2 B3 B4 B7 B8 B9 B12 B27 B13 B16 B18 B19 B20 B21 B22 B23 B24 B25 C2 C4 C5 C6 C7 C9 C11 "
         "D1 D3 D5 D7 D8 D12 D18 D22 D23 D24 D26 D28 D30 D33 D34 D40 D64 D70 D80").split()
# a release of its own, after the one with the steps above; D83 is read on the day, and D95 and D97 need none of the others
ONE_SET = ["D81", "D82", "D83", "D95", "D97", "D99"]
# one more release of its own: the site stays up
SUITES = ["D90", "D91", "D92", "D93"]
LATER = ["D42", "D43"]


class Leg:
    def __init__(self, work, cluster, tree, clock):
        self.w, self.c, self.tree, self.phase = work, cluster, tree, clock
        self.temp = work + "/first-tmp"
        self.old_keys, self.keys = self.temp + "/samen_core_keystore", work + "/first-keys"
        self.old_app, self.app = App(work + "/old/ledgerly", APP), App(tree + "/ledgerly", APP)
        self.web = None

    def run(self):
        self.build_old()
        self.fill()
        self.upgrade()
        self.day()
        self.use()
        self.way_back_on_the_upgraded_database()
        self.way_back_from_the_backup()
        self.one_set()
        self.suites()
        self.managed()

    def env(self, **more):
        return {"DATABASE_URL": self.c.url("first"), "SECRET_KEY_BASE": SECRET, "PHX_HOST": "localhost", "REHEARSAL": HERE, "REHEARSAL_FILES": self.w + "/first-files", **more}

    def new_env(self, **more):
        return self.env(**{"DATABASE_URL": self.c.url("first") + "?sslmode=require", "DATABASE_SSL_CACERTFILE": self.c.ca, "SAMEN_KMS_KEY_DIR": self.keys, "MAIL_PROVIDER": "none", **more})

    # ── the app of v0.1.0 ──
    def build_old(self):
        archive(REV, self.w + "/old")
        core = self.w + "/old/samen_core"
        self.phase("first: the generator of v0.1.0", lambda: (sh("mix deps.get", cwd=core, env=NO_LANE), sh(["mix", "samen.gen.app", "--module", MODULE, "--prefix", "lg", "--abbrev", "ldr", "--web", "--api", "--deploy", "--no-compile", "--target", os.path.dirname(self.old_app.path)], cwd=core, env=NO_LANE)))
        shutil.copy(self.w + "/old/driftwood/mix.lock", self.old_app.path)   # the packages of its day
        # what the generator does after it compiled, here with those packages
        self.phase("first: the first compile of the old app", lambda: [sh("mix " + c, cwd=self.old_app.path, env=NO_LANE) for c in ("deps.get", "samen.catalog.dump --output schema.dict.json", "samen.verify.api_contract --version v1 --update")])
        # what this app needed before it could run in production at all: a prod.exs, and the key store of files
        self.old_app.write("config/prod.exs", "import Config\n\nconfig :logger, level: :info\n")
        # the migrations of v0.1.0 name the database role of whoever built that release, unless the app names its own
        self.old_app.sub(CONFIG, 'import_config "', 'config :ledgerly, :aud_event_app_role, "%s"\n\nimport_config "' % self.c.user)
        s = self.old_app.read(RUNTIME)
        self.old_app.write(RUNTIME, s[:s.index("  # --- KMS env (SAMEN_KMS_*)")] + "  config :samen_core, :kms_adapter, Samen.Kms.FileBacked\nend\n")
        self.phase("first: release of the old app", self.old_app.release)
        self.old = Release(self.old_app.path + "/_build/prod/rel/ledgerly", APP, self.env(), self.temp)

    def fill(self):
        self.c.create("first")
        self.old.eval("Ledgerly.Release.migrate")
        self.old.start()
        said = self.old.rpc('Code.eval_file("%s/first_fill.exs"); :ok' % HERE)
        self.ids = json.loads(re.search(r"JSON (.*)", said).group(1))
        self.books = books.filled(self.c, "first", said, B)
        self.old.stop()
        # not data of the app: the partitions of other months, and the row of the running node, which goes when it stops
        empty = sorted(t for t, n in self.c.counts("first").items() if n == 0 and t != "oban_peers" and not t.startswith("aud_event_"))
        check("every table of the old app has data", not empty, empty)
        self.c.create("first_dev", "first")

    # ── the guide, step by step ──
    def upgrade(self):
        ref = App(self.w + "/reference/ledgerly", APP)                                                                          # A5
        sh(["mix", "samen.gen.app", "--module", MODULE, "--prefix", "lg", "--abbrev", "ldr", "--web", "--api", "--deploy", "--no-reserve-abbrevs", "--no-compile", "--target", os.path.dirname(ref.path)], cwd=self.tree + "/samen_core", env=NO_LANE)
        shutil.copytree(self.old_app.path, self.app.path, ignore=shutil.ignore_patterns("_build", "deps", ".git"))
        # the development database of the rehearsal: a copy of the filled one
        self.app.append("config/dev.exs", 'config :ledgerly, Ledgerly.Repo, hostname: "localhost", port: %d, username: "%s", database: "first_dev"\n' % (self.c.port, self.c.user))
        self.app.append("config/test.exs", 'config :ledgerly, Ledgerly.Repo, hostname: "localhost", port: %d, username: "%s"\n' % (self.c.port, self.c.user))
        self.steps = Steps(self.app, ref, self.tree, NO_LANE, self.c.user, self.w + "/old")
        for step in ORDER:
            print("  step " + step, flush=True)
            getattr(self.steps, step)()
        self.gap()
        root = self.phase("first: release of the upgraded app", lambda: self.app.release(self.w + "/first-new"))
        self.new = Release(root, APP, self.new_env(), self.w + "/first-new-tmp")
        for step in ONE_SET:
            print("  step " + step, flush=True)
            getattr(self.steps, step)()
        root = self.phase("first: release with Billing and Support once (D81)", lambda: self.app.release(self.w + "/first-one-set"))
        self.next = Release(root, APP, self.new_env(), self.w + "/first-one-set-tmp")
        for step in SUITES:
            print("  step " + step, flush=True)
            getattr(self.steps, step)()
        self.gap()
        self.steps.tests()
        gate = self.phase("first: the gate of the upgraded app (G2)", lambda: sh("bash ci.sh", cwd=self.app.path, env={**NO_LANE, "MIX_ENV": "test", "PGPORT": str(self.c.port)})[1])
        check("the gate passes", "ledgerly CI gate: ALL PASSED" in gate, gate)
        root = self.phase("first: release with labels, contacts, content and conversations as the framework's (D90 to D93)", lambda: self.app.release(self.w + "/first-suites"))
        self.last = Release(root, APP, self.new_env(), self.w + "/first-suites-tmp")

    def gap(self):
        """C1: the columns the code asks for, and the ones the database has."""
        self.steps.mix("samen.catalog.dump", "--output", self.w + "/first.dict.json")
        with open(self.w + "/first.dict.json", encoding="utf-8") as f:
            want = {(t["table_name"], x["column_name"]) for t in json.load(f)["tables"] for x in t["fields"]}
        have = {(t, x) for t, x in self.c.rows("first_dev", "select table_name, column_name from information_schema.columns where table_schema='public'")}
        check("the database has every column the code asks for", want and not want - have, sorted(want - have))
        ours = {t for t, _ in want}
        check("no column of the old app is left over", not {x for x in have - want if x[0] in ours}, sorted(x for x in have - want if x[0] in ours))

    # ── the production day (step D36) ──
    def place_keys(self, source, to):
        """A9: a copy, then the modes. Never into a directory that holds one."""
        shutil.rmtree(to, ignore_errors=True)
        shutil.copytree(source, to)
        for p, mode in (("", 0o700), ("/subjects", 0o700), ("/master.key", 0o600)):
            os.chmod(to + p, mode)

    def field_moves(self, back=False):
        """D26: the UPDATE of the guide for a field that moved to another vault, and its reverse."""
        sql = statement(the_guide(), "D26", "UPDATE pii_vault", {"abc_widget": "ldr_record", "abc_id": "ldr_id"})
        if back:
            sql = sql.replace("pii_sensitive", "pii_other").replace("pii_secret", "pii_sensitive").replace("pii_other", "pii_secret")
        self.c.sql("first", sql)

    def people(self):
        """B27: the people of v0.1.0 had no password. Each gets one, on the user they have, with the two lines of the guide."""
        self.new.command("operator_create", '["root@example.test", "--password-stdin"]', inp=PASSWORD + "\n")
        for org, tag in ((A, "a"), (B, "b")):
            email = "ada-%s@example.test" % tag
            dry, apply = release_lines(the_guide(), "B27", "account_connect", {"ada@example.com": email, "<organisation id>": org})
            user = self.c.sql("first", "select lou_id from lou_user where lou_org_id='%s'" % org)
            signs_in = lambda: self.c.sql("first", "select count(lou_credential_id) from lou_user where lou_org_id='%s'" % org)
            said = self.new.command("account_connect", dry)
            check("the dry run names the user and changes nothing", user in said and signs_in() == "0", said)
            said += self.new.command("account_connect", apply.replace('"--apply"', '"--password-stdin", "--apply"'), inp=PASSWORD + "\n")
            check("the person has a sign-in on the user of before, and no address was printed", signs_in() == "1" and email not in said, signs_in())
        self.c.sql("first", "UPDATE loo_org SET loo_onboarded_at = now() WHERE loo_onboarded_at IS NULL")

    def bind(self):
        line = confirmed(self.new.command("kms_bind", "[]", check=False), "kms_bind")
        check("kms_bind: the dry run prints the line to run", line)
        self.new.command("kms_bind", line)

    def day(self):
        before = self.c.counts("first")
        self.old.start()
        check("the old API key answers before the day", self.records(self.old) == 200)
        self.phase("first: the old app stops", self.old.stop, down=True)
        self.phase("first: backup of the database", lambda: self.c.backup("first", self.w + "/first.dump"), down=True)
        self.phase("first: copy of the key directory (A9)", lambda: self.place_keys(self.old_keys, self.keys), down=True)
        self.phase("first: the migrations", lambda: self.new.eval("Ledgerly.Release.migrate"), down=True)
        self.phase("first: the database and the key store belong together (B24)", self.bind, down=True)
        self.phase("first: the fields that moved (D26)", self.field_moves, down=True)
        self.phase("first: the new app starts", self.new.start, down=True)
        self.phase("first: accounts of the people (B27)", self.people)
        after = self.c.counts("first")
        check("no table lost a row", not lost(before, after), lost(before, after))
        check("the schema is where this release needs it", "RESULT: the migration would succeed" in self.new.with_repo(SCHEMA_STATUS))

    def records(self, release):
        return Web(release.base).get("/api/v1/records", authorization="Bearer sk_rehearsal_a")[0]

    # ── the app in use ──
    def use(self):
        self.web = w = Web(self.new.base).login("ada-a@example.test")
        check("the API key of before answers", self.records(self.new) == 200)
        check("a protected value of before is read in clear by its organisation", "clear secret a" in w.open("/records"))
        check("the owner reaches the settings", "settings" in w.open("/settings/privacy"))
        check("the operator reaches the accounts", Web(self.new.base).login("root@example.test").open("/operator/accounts"))
        check("the other organisation does not see them", "clear secret a" not in Web(self.new.base).login("ada-b@example.test").open("/records"))
        doomed = self.ids["doomed"]
        page = w.open("/settings/privacy/" + doomed)
        code, _, body = w.submit(page, "privacy-export-form")
        check("the export through the page holds the protected value", code == 200 and "erase me after the upgrade" in body, code)
        check("the erasure refuses other words", "wrong_words" in w.submit(page, "privacy-erase-form", {"typed": "ERASE"})[1].get("location", ""))
        w.submit(page, "privacy-erase-form", {"typed": "ERASE " + doomed[-8:]})
        self.wait("the erasure through the page is done", lambda: self.shredded(doomed))
        check("its key is a tombstone", os.path.exists("%s/subjects/%s.tombstone" % (self.keys, doomed)) and not os.path.exists("%s/subjects/%s.dek" % (self.keys, doomed)))
        self.chain(self.new)

    def shredded(self, subject):
        return self.c.sql("first", "select string_agg(distinct state, ',') from pii_vault where subject_id='%s'" % subject) == "shredded"

    def wait(self, what, ready, seconds=60):
        import time
        for _ in range(seconds * 2):
            if ready():
                return check(what, True)
            time.sleep(0.5)
        check(what, False, "not within %d s" % seconds)

    def chain(self, release):
        seen = release.chain()
        check("the audit chain verifies", chain_intact(seen), seen)

    # ── the way back ──
    def old_reads(self):
        seen = self.old.rpc('Code.eval_file("%s/first_old_read.exs"); :ok' % HERE)
        n, of = map(int, re.search(r"read: (\d+) of (\d+)", seen).groups())
        return n, of, seen

    def way_back_on_the_upgraded_database(self):
        """The old code on the migrated database: the app is up, and what the migrations renamed is not readable."""
        self.phase("first, back: the new app stops", self.new.stop)
        self.place_keys(self.keys, self.old_keys)
        self.field_moves(back=True)
        self.phase("first, back: the old app starts on the upgraded database", self.old.start)
        n, of, seen = self.old_reads()
        check("the old code reads records and keys, and not what the migrations renamed", self.records(self.old) == 200 and 0 < n < of and "Billing" in seen, seen)
        self.old.stop()
        self.place_keys(self.old_keys, self.keys)
        self.field_moves()
        self.phase("first, forward again: the new app starts", self.new.start)
        page = self.web.open("/records")
        check("the person is still signed in after the way back and forward", "clear secret a" in page)
        check("what the old code wrote is there", "written by the old code" in page)
        self.chain(self.new)

    def way_back_from_the_backup(self):
        """The whole way back: the backup of the day, with the keys of today, because a key directory of the backup would undo an erasure."""
        self.new.stop()
        self.c.create("first_later", "first")
        self.phase("first, whole way back: the backup is restored", lambda: self.c.restore("first", self.w + "/first.dump"))
        self.place_keys(self.keys, self.old_keys)
        self.old.start()
        n, of, seen = self.old_reads()
        check("the old code reads all of the restored database", n == of, seen)
        check("a person erased after the upgrade stays erased", "erase me after the upgrade" not in seen, seen)
        self.old.stop()
        self.place_keys(self.old_keys, self.keys)
        self.phase("first, forward from the backup: the migrations", lambda: self.new.eval("Ledgerly.Release.migrate"))
        self.new.env["SAMEN_ERASURES_DATABASE_URL"] = self.c.url("first_later") + "?sslmode=require"
        line = confirmed(self.new.command("kms_after_restore", '["--from-database"]', check=False), "kms_after_restore")
        check("the erasures made since the backup are found (D40)", line)
        self.new.command("kms_after_restore", line)
        self.bind()
        self.field_moves()
        self.new.start()
        self.people()
        self.web = Web(self.new.base).login("ada-a@example.test")
        check("the app works again", "clear secret a" in self.web.open("/records"))
        check("the erasure of after the backup is done again", self.shredded(self.ids["doomed"]))
        self.chain(self.new)

    # ── Billing and Support once ──
    def one_set(self):
        books.Day("first", self.c, "first", self.phase, self.steps.books.sets, self.new, self.next, (A, "ada-a@example.test"), self.books).run(self.w + "/first-one-set.dump")
        self.old, self.new = self.new, self.next

    # ── the other scopes in the framework ──
    def suites(self):
        visitor = lambda: Visitor((self.new, self.last), "/api/v1/records", {"authorization": "Bearer sk_rehearsal_a"})   # noqa: E731
        suites.Day(self.c, "first", self.phase, self.new, self.last, visitor, A).run(self.w + "/first-suites.dump")
        self.old, self.new = self.new, self.last

    # ── the managed key store and back ──
    def managed(self):
        for step in LATER:
            getattr(self.steps, step)()
        root = self.phase("first: release for the managed key store (D42)", lambda: self.app.release(self.w + "/first-managed"))
        key = re.findall(r"k1:[A-Za-z0-9+/=_-]{40,}|[A-Za-z0-9+/]{42,}=*", self.steps.mix("samen.kms.generate_master_key"))[-1]
        app = Release(root, APP, self.new_env(SAMEN_KMS_MASTER_KEYS=key if key.startswith("k1:") else "k1:" + key), self.w + "/first-managed-tmp")
        self.phase("first, managed: the app stops", self.new.stop, down=True)
        self.phase("first, managed: the migration", lambda: app.eval("Ledgerly.Release.migrate"), down=True)
        self.confirm(app, "kms_import", down=True)
        self.phase("first, managed: the app starts", app.start, down=True)
        self.web.base = app.base
        check("still signed in, and the values read, on the managed store", "clear secret a" in self.web.open("/records"))
        app.stop()
        check("the release for the key directory does not start on it", self.new.refuses() and "refuses to boot" in self.new.said(), self.new.said())
        self.confirm(app, "kms_export", down=True)
        self.phase("first, managed and back: the app starts", self.new.start, down=True)
        self.web.base = self.new.base
        check("the values read on the key directory again", "clear secret a" in self.web.open("/records"))
        self.chain(self.new)
        self.new.stop()

    def confirm(self, app, command, down):
        line = confirmed(self.phase("first, managed: %s, dry run" % command, lambda: app.command(command, "[]", check=False), down), command)
        check(command + ": the dry run prints the line to run", line)
        self.phase("first, managed: " + command, lambda: app.command(command, line), down)

    def stop(self):
        for name in ("old", "new", "next", "last"):
            if hasattr(self, name):
                getattr(self, name).stop()
