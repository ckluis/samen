"""Billing and Support, which both apps had twice, in the framework once (steps D80 to D83): the edits of an app, and the day it is done
on, with the way back and forward again. Both legs use it. Before the day the operator's tables have rows of the operator organisation
alone, and one subscription an organisation pays the app's own company for stands in both books."""
import html
import json
import re
import time

from lib import HERE, SCHEMA_STATUS, Fail, Web, check, chain_intact, lost

OP = "0f000000-0000-4000-8000-0000000000aa"
CONFIG = "config/config.exs"
STAMPS = {"shape": "20261228090000", "suites": "20261228100000"}
PAGES = ("/operator/accounts", "/operator/billing", "/operator/revenue", "/operator/desk")
FIRST = "a1110000-0000-4000-8000-0000000000"


def abbrevs(text):
    return dict(re.findall(r'(\w+): "(\w{3})"', text))


def words(page):
    """What a person reads on a page: no markup, no script, one space between words."""
    page = re.sub(r"(?s)<(script|style|head)\b.*?</\1>", " ", page)
    return " ".join(html.unescape(re.sub(r"<[^>]+>", " ", page)).split())


def joined(counts, sets):
    """The counts of the tables after the operator's rows moved into the organisations' tables."""
    after = dict(counts)
    for role, prefix in sets[1].items():
        after["%s_%s" % (sets[0][role], role)] += after.pop("%s_%s" % (prefix, role))
    return after


def to_move(said):
    """The number a dry run of step D80 says to give with --count, or None."""
    n = re.search(r"(\d+) to move; nothing was changed\. To move them, add --apply --count (\d+)", said)
    return n and n.group(1) == n.group(2) and n.group(1) or None


class Edits:
    """The steps on the source of an app. `mix` runs a task in it, on its development database."""

    def __init__(self, app, mix):
        self.a, self.mix = app, mix
        self.billing, self.operator = "lib/%s/billing.ex" % app.name, "lib/%s/operator.ex" % app.name
        s = app.read(self.operator)
        i = s.index("  use Samen.Scopes.Billing,")
        j = s.index("  use Samen.Scopes.Support,", i)
        self.sets, self.desk = [abbrevs(app.read(self.billing)), abbrevs(s[i:j])], abbrevs(s[j:])
        check("both mounts name the same ten resources", len(self.sets[0]) == 10 and set(self.sets[0]) == set(self.sets[1]), self.sets)
        check("the operator's module has nothing but Billing and Support left, and Support has eight resources", s.count("  use Samen.Scopes.") == 2 and len(self.desk) == 8, self.desk)

    def D80(self):
        """The checkout writes to the operator's book, and the release has the command that moves what is in the other. The migration of
        point 8 of step D81 is here too: it goes to production in a release before that step."""
        a = {"m": self.a.module, "n": self.a.name}
        platform = "%%{namespace: %(m)s.Operator, repo: %(m)s.Repo, otp_app: :%(n)s}" % a
        slots = "".join("config :samen_core, :%s, {Samen.Billing.PlatformMirror, %s}\n" % (slot, platform) for slot in ("billing_checkout_mirror", "billing_mirror"))
        self.a.sub(CONFIG, 'import_config "', slots + '\nimport_config "')
        self.a.sub("lib/%(n)s/release.ex" % a, "  defp server_command(", """  def platform_rows(args) when is_list(args) do
    platform = %%{namespace: %(m)s.Operator, repo: %(m)s.Repo, otp_app: :%(n)s}
    server_command(args, fn args, _mods, io -> Samen.Billing.PlatformRows.command(platform, %(m)s.Billing, args, io.out) end)
  end

  defp server_command(""" % a)
        self.a.migration(STAMPS["shape"], "billing_as_the_framework_has_it", """for {subscription, event} <- @sets do
      execute("ALTER TABLE #{event}_subscription_event ALTER COLUMN #{event}_occurred_at TYPE timestamp")
      create_if_not_exists unique_index("#{subscription}_subscription", ["#{subscription}_provider_subscription_ref"], name: "#{subscription}_subscription_provider_ref_index")
    end""", ":ok", attrs="\n  @sets [%s]\n" % ", ".join('{"%s", "%s"}' % (m["subscription"], m["subscription_event"]) for m in self.sets))

    def D81(self):
        """The mounts go: the framework's Billing has the tables of the first, and the rows of the second in them. Support was the operator's
        alone, and its tables stay as they are; the module that held it is empty then, and goes too."""
        m = self.a.module
        self.a.remove(self.billing)
        self.a.remove(self.operator)
        c = self.a.read(CONFIG)
        for old, new in (("Billing", "Billing"), ("Operator", "Support")):
            c, n = re.subn(r"(?m)^( +)%s\.%s(,?)$" % (m, old), r"\1Samen.Scopes.%s\2" % new, c)
            check("%s stands in the two lists of domains" % new, n == 2, n)
        lines = ["[%s]" % ", ".join('%s: "%s"' % kv for kv in names.items()) for names in self.sets + [self.desk]]
        suites = """config :samen_core, Samen.Scopes.Billing,
  adopted_from: %s.Billing,
  prefixes: %s,
  merged_from: %s.Operator,
  merged_prefixes: %s

config :samen_core, Samen.Scopes.Support, adopted_from: %s.Operator, prefixes: %s

""" % (m, lines[0], m, lines[1], m, lines[2])
        self.a.write(CONFIG, c)
        self.a.sub(CONFIG, 'import_config "', suites + 'import_config "')
        call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :" + self.a.name + ", repo: " + m + ".Repo)"
        self.a.migration(STAMPS["suites"], "billing_and_support_suites", call % ("up", 5), call % ("down", 3))

    def D99(self):
        """The indexes of the suites the app lists since D81; it does not start without them."""
        call = "Samen.Schema.%s(__MODULE__, version: %d, otp_app: :" + self.a.name + ", repo: " + self.a.module + ".Repo)"
        self.a.migration("20261230110000", "indexes_for_much_data", call % ("up", 10), call % ("down", 9))


class Day:
    """The day. `one` is the release with step D80, which runs when it starts, and `two` the one with step D81."""

    def __init__(self, leg, cluster, db, phase, sets, one, two, tenant, ids):
        self.leg, self.c, self.db, self.phase, self.sets, self.one, self.two = leg, cluster, db, phase, sets, one, two
        self.tenant, self.person, self.ids = tenant[0], tenant[1], ids

    def run(self, backup):
        self.dry_run()
        self.platform_rows()
        before, seen = self.c.counts(self.db), self.figures(self.one)
        said = self.status()
        check("the dry run says what moves", "RESULT: the migration would succeed" in said and "row(s) move into" in said, said)
        self.down("the app stops", self.one.stop)
        self.down("backup of the database", lambda: self.c.backup(self.db, backup))
        self.down("the migration (D82)", self.migrate)
        self.down("the new release starts", self.two.start)
        self.one_set(before)
        self.same(seen, self.two)
        self.tenants_page(self.two)
        self.keys()
        self.customer()
        seen, held = self.figures(self.two), self.c.counts(self.db)
        self.back(seen, before)
        self.down("forward again: the migration", self.migrate)
        self.down("forward again: the new release starts", self.two.start)
        self.same(seen, self.two)
        after = self.c.counts(self.db)
        check("no table lost a row on the way back and forward", not lost(held, after), lost(held, after))
        check("what the operator wrote before the way back is there", self.plan(self.sets[0]) == "1")
        check("the customer stays erased", self.shredded())
        seen = self.two.chain()
        check("the audit chain verifies", chain_intact(seen), seen)

    def down(self, what, fn):
        return self.phase("%s, one set: %s" % (self.leg, what), fn, down=True)

    def migrate(self):
        self.two.command("migrate", "")

    def status(self):
        return self.two.with_repo(SCHEMA_STATUS)

    # ── before the day ──
    def dry_run(self):
        """The three things the dry run refuses, the site up; two of them are settled at once."""
        table = "%s_plan" % self.sets[1]["plan"], "%s_plan" % self.sets[0]["plan"]
        for n, (t, org) in enumerate(((table[0], self.tenant), (table[1], OP))):
            p = t[:3]
            self.c.sql(self.db, "insert into %s select r.* from (select t from %s t limit 1) x, jsonb_populate_record(null::%s, to_jsonb(x.t) || '{\"%s_id\": \"%s%02d\", \"%s_org_id\": \"%s\", \"%s_provider_plan_ref\": null}') r" % (t, t, t, p, FIRST, n, p, org, p))
        said = self.status()
        check("a row of an organisation in the operator's set is named, and refused", "%s is the operator's, and 1 row(s)" % table[0] in said and FIRST + "00" in said, said)
        check("a row of the operator in the organisations' set is named, and refused", "%s is the organisations' own, and 1 row(s)" % table[1] in said and FIRST + "01" in said, said)
        check("a subscription in both books is named, and refused", self.both_books(said) and "the migration would REFUSE" in said, said)
        for t in table:
            self.c.sql(self.db, "delete from %s where %s_id::text like '%s%%'" % (t, t[:3], FIRST))
        said = self.status()
        check("the two rows that are gone are refused no more", "is the operator's, and" not in said and "is the organisations' own, and" not in said and self.both_books(said), said)

    def both_books(self, said):
        t = ["%s_subscription" % s["subscription"] for s in self.sets]
        return "%s and %s have 1 row(s) with the same" % tuple(t) in said

    def platform_rows(self):
        """D80, with the app stopped. Until it is done the migration stops, and changes nothing."""
        self.down("the app stops for D80", self.one.stop)
        before = self.c.counts(self.db)
        try:
            self.migrate()
            said = "the migration ran"
        except Fail as e:
            said = str(e)
        check("the migration refuses a subscription that is in both books, and changes nothing", self.both_books(said) and self.c.counts(self.db) == before, said)
        said = self.one.command("platform_rows", "[]")
        n = to_move(said)
        check("the dry run of D80 names the one subscription of both books", n == "1" and "in both books" in said and self.tenant in said, said)
        said = self.down("the subscription moves (D80)", lambda: self.one.command("platform_rows", '["--apply", "--count", "%s"]' % n))
        check("it stands in the operator's book alone", "1 of 1 moved" in said and "no subscription to move" in self.one.command("platform_rows", "[]"), said)
        self.down("the app starts after D80", self.one.start)

    # ── what the operator and an organisation see ──
    def figures(self, release):
        """The operator's pages, as a person reads them."""
        w = Web(release.base).login("root@example.test")
        seen = {p: words(w.open(p)) for p in PAGES}
        check("the console shows the money and the desk", "$49" in seen["/operator/billing"] and "ticket subject op" in seen["/operator/desk"], seen)
        return seen

    def same(self, before, release):
        after = self.figures(release)
        for p in PAGES:
            check(p + " says what it said", after[p] == before[p], "%s\n%s" % (before[p], after[p]))

    def tenants_page(self, release):
        """The operator's customer and plan are in the organisations' tables now. No organisation sees them."""
        w = Web(release.base).login(self.person)
        page = words(w.open("/billing"))
        check("an organisation's own billing page shows its own customer", self.ids["theirs"] in page, page)
        check("and nothing of the operator's", not [x for x in (self.ids["ours"], self.ids["doomed_name"]) if x in page], page)

    def one_set(self, before):
        after = self.c.counts(self.db)
        want = joined(before, self.sets)
        left = sorted(t for t in after if t[:3] in self.sets[1].values())
        check("the operator's ten billing tables are gone", not left, left)
        for t in ("%s_%s" % (p, role) for role, p in self.sets[0].items()):
            check(t + ": the rows of both sets, and no other", after[t] == want[t], (want[t], after[t]))
        # the catalog has a row for each table and each column: ten tables went, and the migration of D99 makes the list of stopped addresses (D98)
        check("the list of stopped addresses is there, and it is empty", "dlv_stopped_address" not in before and after.get("dlv_stopped_address") == 0, after.get("dlv_stopped_address"))
        check("the catalog lost the ten tables and gained that one", after["tam_table"] == want.pop("tam_table") - 10 + 1 and after["fld_field"] < want.pop("fld_field"), after["tam_table"])
        check("no other table lost a row", not lost(want, after), lost(want, after))

    def keys(self):
        """D83: the key that names the operator's domain is listed, with what it opens, and is not changed."""
        t = "select string_agg(to_jsonb(k)::text, '' order by k::text) from lok_api_key k"
        before = self.c.sql(self.db, t)
        said = self.two.eval("Samen.Scope.ApiKeyReach.command(%s.Repo)" % self.two.module)
        check("the key that names the operator's domain is listed with what it opens (D83)", "1 live API key(s) to look at" in said and self.ids["key"] in said and "operator [read] opens nothing" in said, said)
        check("no key was changed", self.c.sql(self.db, t) == before)

    # ── a customer whose row moved ──
    def customer(self):
        doomed = self.ids["doomed"]
        said = self.two.rpc('System.put_env("REHEARSAL_CUSTOMER", "%s"); Code.eval_file("%s/books_customer.exs"); :ok' % (doomed, HERE))
        check("a protected value of a customer that moved is revealed with a grant, and not without", "with: moved@example.test" in said and "without: :denied" in said, said)
        w = Web(self.two.base).login("root@example.test")
        page = w.open("/settings/privacy/" + doomed)
        code, _, body = w.submit(page, "privacy-export-form")
        check("the export of that customer holds the value", code == 200 and "moved@example.test" in body, (code, body))
        w.submit(page, "privacy-erase-form", {"typed": "ERASE " + doomed[-8:]})
        for _ in range(120):
            if self.shredded():
                break
            time.sleep(0.5)
        check("the erasure of that customer is done", self.shredded())

    def shredded(self):
        return self.c.sql(self.db, "select string_agg(distinct state, ',') from pii_vault where subject_id='%s'" % self.ids["doomed"]) == "shredded"

    def plan(self, names):
        return self.c.sql(self.db, "select count(*) from %s_plan where %s_name = 'written after the merge' and %s_org_id = '%s'" % ((names["plan"],) * 3 + (OP,)))

    # ── the way back ──
    def back(self, seen, before):
        self.two.rpc('Ash.Seed.seed!(Samen.Scopes.Billing.Plan, %%{org_id: "%s", name: "written after the merge"}); :ok' % OP)
        self.down("back: the new release stops", self.two.stop)
        self.down("back: the way back of the migration", lambda: self.two.eval("Ecto.Migrator.with_repo(%s.Repo, &Ecto.Migrator.run(&1, :down, step: 2))" % self.two.module))
        self.down("back: the release before starts", self.one.start)
        self.same(seen, self.one)
        after = self.c.counts(self.db)
        check("the operator's tables are there again, and no table lost a row", not lost(before, after), lost(before, after))
        check("what the operator wrote after the merge is in its own table", self.plan(self.sets[1]) == "1" and self.plan(self.sets[0]) == "0")
        check("a customer erased after the merge stays erased", self.shredded())
        self.down("forward again: the release before stops", self.one.stop)


def filled(cluster, db, answer, org):
    """The names and ids `books.exs` printed, and an API key of the organisation `org` whose scope names the operator's domain."""
    ids = json.loads(re.search(r"BOOKS (.*)", answer).group(1))
    ids["key"] = cluster.sql(db, "update lok_api_key set lok_scopes = '{\"operator\": [\"read\"]}' where lok_org_id = '%s' returning lok_id" % org).split()[0]
    return ids
