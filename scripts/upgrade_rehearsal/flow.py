"""The second leg: an app of 2026-12-23, the day before the framework's suites and the steps of a workflow. It has people with
passwords, sessions, an API key, and flat workflows that ran. It goes through D30 to D70 with nobody signed out and the site never
down, back to the old code, and forward again. Then Billing and Support become one (D80 to D83), a day of its own with the site down. All that is the
release 0.9.0. From there the app goes to this tree by docs/upgrade/from-v0.9.0.md: with the site up as far as it can (newest.py), and then the earlier
engines end, on a day with the site down."""
import json
import os
import re
import shutil
import time

import books
import newest
from lib import (HERE, NO_LANE, PASSWORD, SCHEMA_STATUS, SECRET, App, Fail, Release, Visitor, Web, archive, chain_intact, check, lost, own_registry, reserve, sh)

REV = "69778cf9cf97886beede39c26874a3ca2234fdce"
APP, MODULE, PERSON, KEY = "loadbook", "Loadbook", "ada-c@example.test", "Bearer sk_rehearsal_c"
CONFIG, ROUTER = "config/config.exs", "lib/loadbook_web/router.ex"
AUTOMATION = {"lwf": "Workflow", "lbm": "Reminder", "les": "Escalation", "lbn": "Run"}
OURS = {"dwf": "lwf", "drm": "lbm", "des": "les", "dru": "lbn"}
# the steps of the guide this leg does
DONE = "A6 D28 D30 D33 D34 D40 D50 D51 D52 D53 D54 D55 D70 D80 D81 D82 D83 D85 D99".split()
# the same for the guide from 0.9.0, and the steps this app has nothing for
FROM_NINE = "A1 B1 D59".split() + newest.STEPS
NOT_HERE = {"B2": "the app has a registry of its own since D85", "B3": "the app has the present names since D12 and D30", "D1": "the app calls none of what is gone",
            "D103": "the app names no such module, and checks no backup"}

ENGINES_END = """defmodule Loadbook.Repo.Migrations.EarlierEnginesEnd do
  use Samen.Migration, phase: :contract

  def up, do: Samen.Automation.Migration.finish_steps(repo(), Loadbook.Automation)
end
"""

SUITES = """
config :samen_core, :repo, Loadbook.Repo

config :samen_core, Samen.Automation.Remind, reminder_module: Loadbook.Automation.Reminder, repo: Loadbook.Repo
config :samen_core, Samen.Automation.Escalate, escalation_module: Loadbook.Automation.Escalation, repo: Loadbook.Repo

config :samen_core, Samen.Scopes.Approvals, adopted_from: Loadbook.Approvals, prefixes: [approval: "lbz"]

config :samen_core, Samen.Scopes.Primitives,
  adopted_from: Loadbook.Primitives,
  prefixes: [notification: "lnt", notification_preference: "lnp", file: "lfl", search_index: "lsh", webhook: "lwh", feature_flag: "lff"]

config :samen_core, Samen.Scopes.Identity,
  adopted_from: Loadbook.Operator,
  prefixes: [
    org: "loo", user: "lou", membership: "lom", role: "lor", api_key: "lok", invitation: "lon",
    credential: "loc", auth_token: "lot", session: "los", user_identity: "loi", login_failure: "lol"
  ]

"""


class Leg:
    def __init__(self, work, cluster, tree, clock):
        self.w, self.c, self.tree, self.phase = work, cluster, tree, clock
        self.keys = work + "/second-keys"
        self.old_app, self.app = App(work + "/old2/loadbook", APP), App(tree + "/loadbook", APP)
        self.cookies = {}

    def run(self):
        self.build_old()
        self.fill()
        self.upgrade()
        self.day()
        self.use()
        self.back_and_forward()
        self.one_set()
        newest.Leg(self).run()
        self.engines_end()

    def build_old(self):
        archive(REV, self.w + "/old2")
        core = self.w + "/old2/samen_core"
        self.phase("second: the generator of 2026-12-23", lambda: (sh("mix deps.get", cwd=core, env=NO_LANE), sh(["mix", "samen.gen.app", "--module", MODULE, "--prefix", "lb", "--abbrev", "lbr", "--web", "--api", "--deploy", "--no-compile", "--target", os.path.dirname(self.old_app.path)], cwd=core, env=NO_LANE)))
        a = self.old_app
        shutil.copy(self.w + "/old2/driftwood/mix.lock", a.path)   # the packages of its day
        reserve(self.w + "/old2", APP, {a: "Loadbook.Automation." + r for a, r in AUTOMATION.items()})
        a.write("lib/loadbook/automation.ex", 'defmodule Loadbook.Automation do\n  @moduledoc "Workflows."\n  use Ash.Domain, validate_config_inclusion?: false\n\n  use Samen.Scopes.Automation,\n    otp_app: :loadbook,\n    repo: Loadbook.Repo,\n    namespace: Loadbook.Automation,\n    abbrevs: %{workflow: "lwf", reminder: "lbm", escalation: "les", run: "lbn"}\nend\n')
        a.write(CONFIG, re.sub(r"(?m)^( +)Loadbook\.Operator,\n", r"\1Loadbook.Operator,\n\1Loadbook.Automation,\n", a.read(CONFIG), count=2))
        a.sub(CONFIG, "config :samen_core, Oban,", "config :samen_core, Samen.AI.Agent, approver_membership: Loadbook.Operator.Membership\n\nconfig :samen_core, Samen.Automation,\n  workflow_module: Loadbook.Automation.Workflow,\n  run_module: Loadbook.Automation.Run,\n  repo: Loadbook.Repo\n\nconfig :samen_core, Oban,")
        d = self.w + "/old2/driftwood/priv/repo/migrations/"
        for name in os.listdir(d):
            if name[:14] in ("20260729320000", "20260921100000"):
                with open(d + name, encoding="utf-8") as f:
                    a.write("priv/repo/migrations/" + name, re.sub(r"(?:\b|(?<=_))(%s)(?=_|\b)" % "|".join(OURS), lambda m: OURS[m.group(1)], f.read()).replace("Driftwood.", "Loadbook."))
        a.sub(ROUTER, "    samen_dev_mailbox_routes()\n", "    samen_dev_mailbox_routes()\n\n    samen_automation_routes(:automation, Loadbook.Automation, repo: Loadbook.Repo, labels: @current_org_labels)\n")
        a.append("config/prod.exs", 'config :loadbook, :aud_event_app_role, "%s"\n' % self.c.user)
        self.phase("second: release of the old app", a.release)
        self.env = {"DATABASE_URL": self.c.url("second") + "?sslmode=require", "DATABASE_SSL_CACERTFILE": self.c.ca, "SECRET_KEY_BASE": SECRET, "PHX_HOST": "localhost", "MAIL_PROVIDER": "none",
                    "SAMEN_KMS_KEY_DIR": self.keys, "REHEARSAL": HERE, "REHEARSAL_FILES": self.w + "/second-files"}
        self.old = Release(a.path + "/_build/prod/rel/loadbook", APP, self.env, self.w + "/second-tmp")

    def fill(self):
        self.c.create("second")
        os.makedirs(self.keys + "/subjects", mode=0o700)
        os.chmod(self.keys, 0o700)
        self.old.eval('Samen.Kms.KeyDir.create_master_key!("%s")' % self.keys)
        self.old.eval("Loadbook.Release.migrate")
        self.old.command("account_create", '["%s", "--org", "Carrier C", "--password-stdin"]' % PERSON, inp=PASSWORD + "\n")
        self.old.start()
        said = self.old.rpc('Code.eval_file("%s/flow_fill.exs"); :ok' % HERE)
        self.ids = json.loads(re.search(r"JSON (.*)", said).group(1))
        self.books = books.filled(self.c, "second", said, "a0000000-0000-4000-8000-000000000001")
        w = Web(self.old.base).login(PERSON)
        w.open("/records")
        self.cookies = w.cookies
        check("the flat workflow runs before", self.fire(self.old, "manual") == "succeeded")

    def A6(self):
        """The versions of Ash that 0.9.0 asks for, in mix.exs and in the lock."""
        a, names = self.app, "ash ash_postgres ash_sql ash_json_api spark".split()
        mix = a.read("mix.exs")
        for name, version in {"ash": "~> 3.43", "ash_postgres": "~> 2.16 and >= 2.16.1", "ash_json_api": "~> 1.9"}.items():
            mix = re.sub(r'\{:%s, "[^"]*"' % name, '{:%s, "%s"' % (name, version), mix)
        a.write("mix.exs", mix)
        sh(["mix", "deps.unlock", *names], cwd=a.path, env=NO_LANE)
        sh("mix deps.get", cwd=a.path, env=NO_LANE)
        locked = a.read("mix.lock")   # the guide: leave out a name the app does not lock
        sh(["mix", "deps.update", *[d for d in names if '"%s": {' % d in locked]], cwd=a.path, env=NO_LANE)

    def upgrade(self):
        shutil.copytree(self.old_app.path, self.app.path, ignore=shutil.ignore_patterns("_build", "deps", ".git"))
        a = self.app
        self.A6()
        own_registry(self.tree, self.w + "/old2", a)                                                                               # D85
        reserve(self.tree, APP, {"lbh": "Loadbook.Automation.Transition"}, app=a)                                                  # D53
        s = a.read(CONFIG)
        for key in "reveal_grant_repo non_pii_repo verify_repo tnt_record_repo query_budget_ledger_repo".split():                 # D30
            s = re.sub(r"config :samen_core, :%s, .*\n" % key, "", s)
        s = re.sub(r"(?m)^( +)Loadbook\.Primitives,\n", r"\1Samen.Scopes.Identity,\n\1Samen.Scopes.Primitives,\n\1Samen.Scopes.Approvals,\n", s, count=2)   # D33, D34
        s = s.replace("Loadbook.Primitives.", "Samen.Scopes.Primitives.").replace("Loadbook.Approvals.Approval", "Samen.Scopes.Approvals.Approval")
        s = s.replace("config :samen_core, Samen.AI.Agent, approver_membership: Loadbook.Operator.Membership", "config :samen_core, Samen.Identity.ActiveMember, membership: Samen.Scopes.Identity.Membership")
        a.write(CONFIG, s)
        a.sub(CONFIG, "  run_module: Loadbook.Automation.Run,\n", "  run_module: Loadbook.Automation.Run,\n  transition_module: Loadbook.Automation.Transition,\n  event_resources: [Loadbook.Vertical.Record],\n")   # D53, D55
        a.sub(CONFIG, 'import_config "', SUITES + 'import_config "')                                                               # D30, D33, D34, D51
        a.remove("lib/loadbook/approvals.ex")
        a.remove("lib/loadbook/primitives.ex")
        s = a.read("lib/loadbook/operator.ex")
        i = s.index("  use Samen.Scopes.Identity,")
        a.write("lib/loadbook/operator.ex", s[:i] + s[s.index("  use ", i + 5):])
        a.sub("lib/loadbook_web/api/key_auth_plug.ex", "Loadbook.Operator.", "Samen.Scopes.Identity.", -1)
        a.sub("lib/loadbook/automation.ex", 'run: "lbn"', 'run: "lbn", transition: "lbh"')
        a.sub(ROUTER, "    samen_home_routes(Loadbook.Operator,", "    samen_settings_routes(:settings, Loadbook.Operator, repo: Loadbook.Repo, labels: @current_org_labels, spine_totp: true, spine_sessions: true)\n    samen_home_routes(Loadbook.Operator,")   # D45
        call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :loadbook, repo: Loadbook.Repo)"
        a.migration("20261224100000", "samen_suites", call % ("up", 3), call % ("down", 1))
        m, n = "Samen.Automation.Migration.", "Loadbook.Automation."
        for stamp, name, up, down in (("20261224100100", "automation_workflow_steps", "add_steps(__MODULE__, %sWorkflow)", "remove_steps(%sWorkflow)"),
                                      ("20261224100200", "automation_run_states", "add_run_states(__MODULE__, %sRun, %sTransition)", "remove_run_states(%sRun, %sTransition)"),
                                      ("20261224100300", "automation_decision_note", "add_decision_note(__MODULE__, %sTransition)", "remove_decision_note(%sTransition)")):
            a.migration(stamp, name, m + up.replace("%s", n), m + down.replace("%s", n), use="Samen.Migration")
        self.edits = books.Edits(a, None)
        self.edits.D80()
        self.phase("second: release of the upgraded app", a.release)
        self.new = Release(a.path + "/_build/prod/rel/loadbook", APP, self.env, self.w + "/second-new-tmp")
        self.edits.D81()
        self.edits.D99()
        root = self.phase("second: release with Billing and Support once (D81)", lambda: a.release(self.w + "/second-one-set"))
        self.next = Release(root, APP, self.env, self.w + "/second-one-set-tmp")

    # ── the day: nothing stops ──
    def visitor(self):
        return Visitor((self.old, self.new), "/api/v1/records", {"authorization": KEY})

    def day(self):
        before, v = self.c.counts("second"), self.visitor()
        self.phase("second: backup of the database", lambda: self.c.backup("second", self.w + "/second.dump"))
        self.phase("second: the migrations, the old app running", lambda: self.new.eval("Loadbook.Release.migrate"))
        check("the schema is where this release needs it", "RESULT: the migration would succeed" in self.new.with_repo(SCHEMA_STATUS))
        seen = self.phase("second: what is overdue (D51)", lambda: self.new.with_repo("IO.inspect(Samen.Jobs.Overdue.report() |> Enum.map(&{&1.trigger, &1.due, &1.held}))"))
        check("what fell due days ago is held", "{:reminder_due, 3, 1}" in seen and "{:schedule_scan, 0, 1}" in seen, seen)
        self.in_use(self.old, "the old app on the migrated database")
        self.phase("second: the new app starts beside the old one", self.new.start)
        self.phase("second: the old app stops", self.old.stop)
        check("somebody was answered the whole time", v.leave(), "%d of %d calls missed" % (v.missed, v.calls))
        after = self.c.counts("second")
        check("no table lost a row", not lost(before, after), lost(before, after))

    def in_use(self, release, who):
        w = Web(release.base, self.cookies)
        check(who + ": the session of before is still signed in, and reads the protected value", "clear secret c" in w.open("/records"))
        check(who + ": the password of before signs in", Web(release.base).login(PERSON).open("/automation"))
        code, _, body = w.get("/api/v1/records", authorization=KEY)
        check(who + ": the API key of before answers", code == 200 and json.loads(body).get("data"), code)
        check(who + ": the flat workflow runs", self.fire(release, "manual") == "succeeded")

    def fire(self, release, which):
        """Starts a stored workflow by hand and waits for its run."""
        wf, last = self.ids[which], "select count(*) from lbn_run where lbn_workflow_id='%s'"
        n = int(self.c.sql("second", last % wf))
        release.rpc('{:ok, _} = Samen.Automation.trigger_manual(%%{workflow_id: "%s", org_id: "%s"})' % (wf, self.ids["org"]))
        for _ in range(60):
            rows = self.c.rows("second", "select lbn_state from lbn_run where lbn_workflow_id='%s' order by lbn_inserted_at desc, lbn_id" % wf)
            if len(rows) > n and all(s in ("succeeded", "failed", "skipped") for s, in rows):
                return rows[0][0]
            time.sleep(0.5)
        return "no run in 30 s"

    # ── the app in use ──
    def use(self):
        self.in_use(self.new, "the new app")
        seen = self.new.rpc("IO.inspect(Samen.Automation.Convert.dry_run())")
        check("the dry run counts the workflows that convert and names the one that is too long (D52)", "converts: 5" in seen and "too_many_actions" in seen, seen)
        seen = self.new.rpc("IO.inspect(Samen.Automation.Convert.convert())")
        check("the flat workflows are converted (D54)", "converted: 5" in seen and "failed: []" in seen, seen)
        check("a converted workflow runs", self.fire(self.new, "manual") == "succeeded")
        check("the one that was not converted runs as it did", self.fire(self.new, "long") == "succeeded")
        check("the stored actions are ones a save would take (D50)", "refused: []" in self.new.rpc("IO.inspect(Samen.Automation.SavedCheck.run())"))
        self.erase()
        self.chain(self.new)

    def erase(self):
        w, doomed = Web(self.new.base, self.cookies), self.ids["doomed"]
        page = w.open("/settings/privacy/" + doomed)
        code, _, body = w.submit(page, "privacy-export-form")
        check("the export through the page holds the protected value", code == 200 and "erase me after the upgrade" in body, code)
        w.submit(page, "privacy-erase-form", {"typed": "ERASE " + doomed[-8:]})
        for _ in range(120):
            if self.erased():
                break
            time.sleep(0.5)
        check("the erasure through the page is done", self.erased())

    def erased(self):
        return self.c.sql("second", "select string_agg(distinct state, ',') from pii_vault where subject_id='%s'" % self.ids["doomed"]) == "shredded"

    def chain(self, release):
        seen = release.chain()
        check("the audit chain verifies", chain_intact(seen), seen)

    def back_and_forward(self):
        v = self.visitor()
        seen = self.phase("second, back: the workflows (D54, --back)", lambda: self.new.rpc("IO.inspect({Samen.Automation.Convert.back_dry_run(), Samen.Automation.Convert.back()})"))
        check("nothing has to be paused or parked for the way back", seen.count("at_work: 0") == 2 and seen.count("pauses: []") == 2, seen)
        self.phase("second, back: the old app starts beside the new one", self.old.start)
        self.phase("second, back: the new app stops", self.new.stop)
        self.in_use(self.old, "the old app again")
        check("the person stays erased for the old app", self.erased())
        self.chain(self.old)
        self.phase("second, forward again: the new app starts beside the old one", self.new.start)
        self.phase("second, forward again: the old app stops", self.old.stop)
        check("somebody was answered the whole time, back and forward", v.leave(), "%d of %d calls missed" % (v.missed, v.calls))
        self.in_use(self.new, "the new app again")
        self.chain(self.new)

    # ── Billing and Support once: a day with the site down ──
    def one_set(self):
        self.new.command("operator_create", '["root@example.test", "--password-stdin"]', inp=PASSWORD + "\n")
        books.Day("second", self.c, "second", self.phase, self.edits.sets, self.new, self.next, (self.ids["org"], PERSON), self.books).run(self.w + "/second-one-set.dump")
        self.in_use(self.next, "the release with one set")

    # ── the earlier engines end: this tree again, with the migration of D59 ──
    def engines_end(self):
        columns = "select count(*) from information_schema.columns where column_name in ('lwf_actions', 'lwf_steps_from_digest', 'lbn_parked_state')"
        a = App(self.w + "/newest/loadbook", APP)
        a.write("priv/repo/migrations/20270104130000_earlier_engines_end.exs", ENGINES_END)
        self.last = Release(self.phase("second, 1.0: release with the end of the engines", lambda: a.release(self.w + "/second-last")), APP, self.env, self.w + "/second-last-tmp")

        # A1 is done by 0.9.0, which still runs on the database
        self.phase("second, 1.0: 0.9.0 starts beside this release", self.next.start)
        self.phase("second, 1.0: this release stops", self.newest.stop)
        down = lambda what, fn: self.phase("second, 1.0: " + what, fn, down=True)
        said = self.next.rpc("IO.inspect(Samen.Automation.Convert.convert())")
        check("A1 converts what it can and names the workflow that is too long", "too_many_actions" in said and self.ids["long"] in said, said)
        down("the app stops", self.next.stop)
        try:
            self.last.command("migrate", "")
            said = "the migration ran"
        except Fail as e:
            said = str(e)
        check("the migration names the workflow that is not converted, and changes nothing", "1 workflow(s) are not converted" in said and self.ids["long"] in said and self.c.sql("second", columns) == "3", said)
        self.phase("second, 1.0: 0.9.0 starts again", self.next.start)
        self.in_use(self.next, "0.9.0 after the refusal")
        self.next.rpc('Ash.get!(Loadbook.Automation.Workflow, "%s", authorize?: false) |> Ash.destroy!(authorize?: false)' % self.ids["long"])

        before = self.c.counts("second")
        down("the app stops for good", self.next.stop)
        down("backup of the database", lambda: self.c.backup("second", self.w + "/second-1.0.dump"))
        down("the migration (D59)", lambda: self.last.command("migrate", ""))
        down("1.0 starts", self.last.start)
        after = self.c.counts("second")
        before["fld_field"] -= 3   # the catalog's rows of the three columns
        check("the columns are gone and no table lost a row", self.c.sql("second", columns) == "0" and not lost(before, after), lost(before, after))
        self.in_use(self.last, "1.0")
        w = Web(self.last.base).login(PERSON)
        check("the workflows are on their page, with the steps in the editor", "flat by hand" in w.open("/automation") and "workflow.second" in w.open("/automation/edit/" + self.ids["manual"]))
        check("the person stays erased", self.erased())
        self.chain(self.last)

    def stop(self):
        for name in ("old", "new", "next", "newest", "last"):
            if hasattr(self, name):
                getattr(self, name).stop()
