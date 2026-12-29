"""The steps of docs/upgrade/from-v0.9.0.md that need no stop: the app on 0.9.0 goes to this tree with the site up, back and forward again. The step that
ends the earlier engines comes after them, with the site down (flow.py). Each function named after a step does what the step says."""
import shutil

from lib import NO_LANE, SCHEMA_STATUS, App, Release, Visitor, check, lost, sh, working_tree

STEPS = ["D100", "D101", "D102", "D104", "D105"]
LANGUAGE = "select table_name from information_schema.columns where column_name in ('loo_language', 'lou_language') order by 1"
ACCOUNT = "select table_name from information_schema.columns where column_name in ('loo_suspended_at', 'lou_new_email', 'qar_account_org_id', 'qas_surface', 'qat_provider_invoice_ref') or column_name like '%\\_subscription\\_items' order by 1"
ZONE = "select table_name from information_schema.columns where column_name in ('loo_time_zone', 'lou_time_zone') order by 1"


def D100(a):
    call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :loadbook, repo: Loadbook.Repo)"
    a.migration("20270102110000", "language_of_a_person", call % ("up", 12), call % ("down", 10))
    session = "  pipeline :browser do\n    plug(:accepts, [\"html\"])\n    plug(:fetch_session)\n"
    a.sub("lib/loadbook_web/router.ex", session, session + "    plug(Samen.Web.Language)\n")


def D101(a):
    call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :loadbook, repo: Loadbook.Repo)"
    a.migration("20270103110000", "fingerprints_to_find_by", call % ("up", 13), call % ("down", 12))


def D102(a):
    call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :loadbook, repo: Loadbook.Repo)"
    # the workflows of this app are in a module of its own, so it adds their column itself
    own = "Samen.Automation.Migration.%s_schedule_time_zone(%sLoadbook.Automation.Workflow)"
    a.migration("20270104110000", "time_zones", call % ("up", 14) + "\n    " + own % ("add", "__MODULE__, "), own % ("remove", "") + "\n    " + call % ("down", 13), use="Samen.Migration")


def D104(a):
    call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :loadbook, repo: Loadbook.Repo)"
    a.migration("20270105110000", "account_actions", call % ("up", 15), call % ("down", 14))


def D105(a):
    a.sub("lib/loadbook/application.ex", "            Loadbook.Repo,\n", "            Loadbook.Repo,\n            {Samen.Schema.Status, Loadbook.Repo},\n")


class Leg:
    def __init__(self, second):
        self.s = second

    def run(self):
        s, tree = self.s, self.s.w + "/newest"
        working_tree(tree)
        sh("mix deps.get", cwd=tree + "/samen_core", env=NO_LANE)
        app = App(tree + "/loadbook", s.app.name)
        shutil.copytree(s.app.path, app.path, ignore=shutil.ignore_patterns("_build", "deps", ".git"))
        for step in STEPS:
            print("  step " + step, flush=True)
            globals()[step](app)
        root = s.phase("second: release of this tree", lambda: app.release(s.w + "/second-newest"))
        s.newest = Release(root, app.name, s.env, s.w + "/second-newest-tmp")
        self.day()

    def day(self):
        s = self.s
        before = s.c.counts("second")
        v = Visitor((s.next, s.newest), "/api/v1/records", {"authorization": "Bearer sk_rehearsal_c"})
        self.migrate()
        s.in_use(s.next, "0.9.0 on the migrated database")
        s.phase("second: this release starts beside 0.9.0", s.newest.start)
        s.phase("second: 0.9.0 stops", s.next.stop)
        s.in_use(s.newest, "this release")
        s.phase("second, back: 0.9.0 starts beside this release", s.next.start)
        s.phase("second, back: this release stops", s.newest.stop)
        s.phase("second, back: the way back of the migration", lambda: s.newest.eval("Ecto.Migrator.with_repo(Loadbook.Repo, &Ecto.Migrator.run(&1, :down, step: 4))"))
        check("the columns are gone", s.c.rows("second", LANGUAGE) == [])
        check("what an operator does with an account is gone", s.c.rows("second", ACCOUNT) == [])
        check("the time zones are gone", s.c.rows("second", ZONE) == [])
        check("the table of fingerprints is gone", s.c.rows("second", "select 1 from pg_tables where tablename = 'pii_lookup'") == [])
        s.in_use(s.next, "0.9.0 again")
        self.migrate()
        s.phase("second, forward again: this release starts beside 0.9.0", s.newest.start)
        s.phase("second, forward again: 0.9.0 stops", s.next.stop)
        check("somebody was answered the whole time, to this release, back and forward", v.leave(), "%d of %d calls missed" % (v.missed, v.calls))
        s.in_use(s.newest, "this release again")
        self.fingerprints()
        s.chain(s.newest)
        after = s.c.counts("second")
        check("no table lost a row", not lost(before, after), lost(before, after))

    def fingerprints(self):
        """Point 3 of D101, once the release before has stopped: every contact and billing customer has a row, and a second run finds nothing left."""
        s = self.s
        for what in ("the fingerprints are made, site up", "the fingerprints again"):
            said = s.phase("second: " + what, lambda: s.newest.rpc("IO.inspect(Samen.Pii.Lookup.backfill())"))
            check("no record is left without fingerprints", "unfinished: 0" in said, said)
        records = s.newest.rpc("IO.inspect(Enum.sum(for r <- Samen.Pii.Lookup.resources(), do: Loadbook.Repo.aggregate(r, :count)))")
        looked_at = s.c.rows("second", "select count(*) from pii_lookup")[0][0]
        check("every contact and billing customer was looked at", looked_at == records != "0", (looked_at, records))

    def migrate(self):
        s = self.s
        s.phase("second: the migration to this release, 0.9.0 running", lambda: s.newest.eval("Loadbook.Release.migrate"))
        check("the schema is where this release needs it", "RESULT: the migration would succeed" in s.newest.with_repo(SCHEMA_STATUS))
        check("a person and an organisation have a language", s.c.rows("second", LANGUAGE) == [["loo_org"], ["lou_user"]])
        have = [table for [table] in s.c.rows("second", ACCOUNT)]
        added = ["loo_org", "lou_user", "qar_account_note", "qas_feedback", "qat_dunning_case"]
        check("an account can be suspended, and notes, feedback and failed payments have a table", [t for t in have if not t.endswith("_subscription")] == added, have)
        check("a subscription has its items", len(have) == len(added) + 1, have)
        check("a schedule has a time zone, and none got one", s.c.rows("second", "select count(*) from lwf_workflow where lwf_schedule_time_zone is not null") in ([["0"]], [[0]]))
        check("a person and an organisation have a time zone", s.c.rows("second", ZONE) == [["loo_org"], ["lou_user"]])
