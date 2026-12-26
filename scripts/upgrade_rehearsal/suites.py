"""The scopes that became domains of the framework after the first three (steps D90 to D93): an app with labels, contacts, content and
conversations of its own moves them, and adds documents and workflows it never had. The tables are made by the migrations of their day."""
import json
import os
import re

from lib import HERE, SCHEMA_STATUS, check, chain_intact, lost

CONFIG = "config/config.exs"
FIXTURES = "/samen_core/test/fixtures/"
# {our module: (the module of the app whose migrations these are, {role as the framework calls it: (their abbrev, ours, the resource)})}
MOUNTS = {
    "Crm": ("Driftwood.Crm", {"company": ("fcm", "lcc", "Company"), "person": ("fpr", "lcn", "Person"), "pipeline": ("fpp", "lcl", "Pipeline"),
                              "opportunity": ("fop", "lco", "Opportunity"), "attachment": ("fat", "lca", "Attachment")}),
    "Cms": ("Demo.CmsScope", {"page": ("cpg", "lma", "Page"), "post": ("cpt", "lmb", "Post"), "block": ("cbl", "lmc", "Block"), "media": ("cmd", "lmd", "Media"),
                              "navigation": ("cnv", "lme", "Navigation"), "seo_meta": ("csm", "lmf", "SeoMeta"), "page_version": ("cpv", "lmx", "Page.Version"),
                              "post_version": ("cvp", "lmy", "Post.Version"), "block_version": ("cbv", "lmz", "Block.Version")}),
    "Chat": ("Driftwood.Chat", {"chat_thread": ("dct", "lha", "ChatThread"), "chat_participant": ("dcp", "lhb", "ChatParticipant"),
                                "chat_message": ("dcm", "lhc", "ChatMessage"), "chat_disclosure_setting": ("dcd", "lhd", "ChatDisclosureSetting")}),
}
MIGRATIONS = ("old_app_sales/20260707100000 old_app_sales/20260721030000 old_app_sales/20260729230000 old_app_workflows/20260706040000 old_app_workflows/20260708170000 "
              "old_app_workflows/20260729220000 old_app_workflows/20260729260000 old_app_workflows/20260729321000 old_app_workflows/20260803130000 old_app_workflows/20260807020000").split()
NEW_NAMES = {ours: "%s.%s" % (scope, resource) for scope, (_, roles) in MOUNTS.items() for _, ours, resource in roles.values()}
# what a `use` calls a resource of Chat, and that it has no place for a history
IN_USE = lambda role: role.replace("chat_", "")   # noqa: E731


def mount(app, tree):
    """What an app with these scopes has before D90: a domain each, in both lists, and their migrations."""
    theirs = {old: ours for _, roles in MOUNTS.values() for old, ours, _ in roles.values()}
    for path in MIGRATIONS:
        folder, stamp = path.split("/")
        name = [f for f in os.listdir(tree + FIXTURES + folder) if f.startswith(stamp)][0]
        with open(tree + FIXTURES + path.replace(stamp, name), encoding="utf-8") as f:
            text = re.sub(r"(?:\b|(?<=_))(%s)(?=_|\b)" % "|".join(theirs), lambda m: theirs[m.group(1)], f.read())
        for scope, (module, _) in MOUNTS.items():
            text = text.replace(module + ".", "%s.%s." % (app.module, scope))
        text = re.sub(r"defmodule \w+\.Repo\.Migrations\.(\w+)", r"defmodule %s.Repo.Migrations.Own\1" % app.module, text)
        app.write("priv/repo/migrations/%s1_own%s" % (stamp[:-1], name[14:]), text)
    for scope, (_, roles) in MOUNTS.items():
        abbrevs = ", ".join('%s: "%s"' % (IN_USE(role), ours) for role, (_, ours, _) in roles.items() if not role.endswith("_version"))
        app.write("lib/%s/%s.ex" % (app.name, scope.lower()), 'defmodule %(m)s.%(s)s do\n  @moduledoc "The %(s)s of this app."\n  use Ash.Domain, validate_config_inclusion?: false\n\n  use Samen.Scopes.%(s)s,\n'
                  "    otp_app: :%(n)s,\n    repo: %(m)s.Repo,\n    namespace: %(m)s.%(s)s,\n    abbrevs: %%{%(a)s}\nend\n" % {"m": app.module, "s": scope, "n": app.name, "a": abbrevs})
    listed(app, "%s.Tags" % app.module, *["%s.%s" % (app.module, s) for s in MOUNTS])


def listed(app, after, *domains):
    """`domains` after `after`, in both lists."""
    text, n = re.subn(r"(?m)^( +)%s,\n" % re.escape(after), lambda m: m.group(0) + "".join("%s%s,\n" % (m.group(1), d) for d in domains), app.read(CONFIG), count=2)
    check("both lists of the config name %s" % after, n == 2, n)
    app.write(CONFIG, text)


def move(app, scope, prefixes):
    """Points 1 and 2 of steps D90 to D92."""
    own, suite = "%s.%s" % (app.module, scope), "Samen.Scopes." + scope
    text, n = re.subn(r"(?m)^( +)%s,\n" % re.escape(own), r"\1%s,\n" % suite, app.read(CONFIG), count=2)
    check("both lists of the config named %s" % own, n == 2, n)
    app.write(CONFIG, text)
    app.append(CONFIG, "config :samen_core, %s,\n  adopted_from: %s,\n  prefixes: [%s]\n" % (suite, own, ", ".join('%s: "%s"' % p for p in prefixes)))
    app.remove("lib/%s/%s.ex" % (app.name, scope.lower()))


def prefixes(scope):
    return [(role, ours) for role, (_, ours, _) in MOUNTS[scope][1].items()]


class Day:
    """The day: the site stays up, and each of the two releases reads what the other wrote."""

    def __init__(self, cluster, db, phase, one, two, visitor, org):
        self.c, self.db, self.phase, self.one, self.two, self.visitor, self.org = cluster, db, phase, one, two, visitor, org

    def rpc(self, release, what, **given):
        """`suites.exs` in the running release: writes a set of rows, or reads the sets that are there."""
        said = release.rpc('System.put_env("REHEARSAL_SUITES", ~S(%s)); Code.eval_file("%s/suites.exs"); :ok' % (json.dumps({"do": what, "org": self.org, **given}), HERE))
        found = re.search(r"JSON (.*)", said)
        check("the script answered", found, said)
        return json.loads(found.group(1))

    def run(self, backup):
        self.sets = [self.rpc(self.one, "write", name="before")]
        before, v = self.c.counts(self.db), self.visitor()
        said = self.two.with_repo(SCHEMA_STATUS)
        check("the dry run says what moves (D90 to D92) and what is made (D93)", "RESULT: the migration would succeed" in said and said.count(": adopted from Ledgerly.") >= 4 and "names of Samen.Scopes.Docs: the framework's own names" in said, said)
        self.phase("first, suites: backup of the database", lambda: self.c.backup(self.db, backup))
        self.phase("first, suites: the migration (D90 to D93), the release before running", lambda: self.two.command("migrate", ""))
        self.sets.append(self.rpc(self.one, "write", name="between"))
        self.reads(self.one, "the release before, on the moved tables")
        self.phase("first, suites: the new release starts beside it", self.two.start)
        self.reads(self.two, "the new release")
        self.sets.append(self.rpc(self.two, "write", name="after"))
        self.reads(self.one, "the release before, what the new one wrote")
        self.phase("first, suites: the release before stops", self.one.stop)
        check("documents are there, which the app never had (D93)", self.rpc(self.two, "document") == {"documents": 1})
        after = self.c.counts(self.db)
        check("no table lost a row", not lost(before, after), lost(before, after))
        self.back(after)
        check("somebody was answered the whole time", v.leave(), "%d of %d calls missed" % (v.missed, v.calls))
        said = self.two.chain()
        check("the audit chain verifies", chain_intact(said), said)

    def reads(self, release, who):
        said = self.rpc(release, "read", sets=self.sets)
        check(who + ": reads the labels, contacts, pages with their history, and conversations, protected values in clear for their organisation and withheld from the operator", said == {s["name"]: "as written" for s in self.sets}, said)

    def back(self, held):
        self.phase("first, suites, back: the release before starts beside the new one", self.one.start)
        self.phase("first, suites, back: the new release stops", self.two.stop)
        self.reads(self.one, "the release before again")
        self.phase("first, suites, forward again: the new release starts", self.two.start)
        self.phase("first, suites, forward again: the release before stops", self.one.stop)
        self.reads(self.two, "the new release again")
        after = self.c.counts(self.db)
        check("no table lost a row on the way back and forward", not lost(held, after), lost(held, after))
