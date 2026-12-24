#!/usr/bin/env python3
"""Assemble the landing page (repo-root index.html) from page.html, screens.css and screens.js.

Every number on the page that describes the tree is computed here, from the tree, at build
time, so a rebuild corrects it. The product screens use the rules of samen_web's own
stylesheet, and the data map is driftwood's committed catalog.

Usage (from the repo root):  python3 site/landing/build.py [out]   (default out: index.html)
       python3 site/landing/build.py --check                      (exit 1 if index.html is stale)
"""
import glob, json, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.dont_write_bytecode = True
import counts


def rel(*p):
    return os.path.join(ROOT, *p)


def count(pattern):
    return len(glob.glob(rel(pattern)))


def claude_md_count(name):
    m = re.search(r"<!--count:%s-->([^<]+)<!--/count-->" % re.escape(name), open(rel("CLAUDE.md")).read())
    if not m:
        sys.exit("build: CLAUDE.md has no <!--count:%s--> marker" % name)
    return m.group(1)


def read(name):
    return open(os.path.join(HERE, name)).read()


def fmt(n):
    """A number that grows is stated as scripts/counts states it: rounded down, "2,400+"."""
    return counts.shown(n)


def gen_gate_steps():
    src = open(rel("samen_core", "priv", "gen_app_flagship_probe.exs")).read()
    m = re.search(r"verifier gate \((\d+) steps", src)
    if not m:
        sys.exit("build: cannot find the generated gate's step count in gen_app_flagship_probe.exs")
    return m.group(1)


def test_files():
    """ExUnit files in the tree: <app>/test/**/*_test.exs for every app and adapter at the root
    (a dependency's own tests, under <app>/deps/, are not matched)."""
    n = len(glob.glob(rel("*", "test", "**", "*_test.exs"), recursive=True))
    if not n:
        sys.exit("build: found no *_test.exs files — refusing to print a zero")
    return n


def code_lines(path):
    """Lines of Elixir that are code: not blank, not a comment, not inside a @moduledoc/@doc
    heredoc. The same rule for every number the page states, so they compare."""
    n, indoc = 0, False
    for line in open(path):
        s = line.strip()
        if indoc:
            if s.startswith('"""'):
                indoc = False
            continue
        if re.match(r'@(moduledoc|doc|typedoc)\s+(~[sS])?"""', s):
            indoc = True
            continue
        if s and not s.startswith("#"):
            n += 1
    return n


def loc(globs):
    files = sorted({f for g in globs for f in glob.glob(rel(g), recursive=True)})
    if not files:
        sys.exit("build: no files for %s — refusing to print a zero" % globs)
    return sum(code_lines(f) for f in files), len(files)


def screens_css(js):
    """The rules of the product's stylesheet that the drawn screens use, then screens.css."""
    css = re.sub(r"/\*.*?\*/", "", open(rel("samen_web/priv/static/assets/samen_ui.css")).read(), flags=re.S)
    used, out, i = set(re.findall(r"[\w-]+", js)), [], 0
    while (b := css.find("{", i)) >= 0:
        depth, j = 1, b + 1
        while depth:
            depth += {"{": 1, "}": -1}.get(css[j], 0)
            j += 1
        sel, body, i = css[i:b].strip(), re.sub(r"\s+", " ", css[b + 1:j - 1]).strip(), j
        if sel.startswith("@"):
            continue
        keep = [s.strip() for s in sel.split(",") if all(c in used for c in re.findall(r"\.([\w-]+)", s))]
        if keep:  # the screens live in shadow roots, where :root and body are :host
            out.append(",".join(":host" if s in (":root", "body") else s for s in keep) + "{" + body + "}")
    return "\n".join(out) + "\n" + read("screens.css")


# the catalog's domains in the page's order, with the name a reader knows them by
DOMAINS = {"Freight": "Freight", "Crm": "CRM", "Support": "Support", "Billing": "Billing", "Marketing": "Marketing",
           "Chat": "Chat", "Automation": "Automation", "Work": "Tasks", "SalesOps": "Sales leads", "Docs": "Documents",
           "Calendar": "Calendar", "Locations": "Locations", "Tags": "Tags", "Approvals": "Approvals",
           "Primitives": "Shared parts", "Operator": "Your company", "Identity": "People and sign-in", "AI": "AI agent", "Replay": "Session replay", "Analytics": "Analytics",
           "Aggregate": "Totals only"}


def data_map():
    """Every table of driftwood's committed catalog as [domain, label, [vault field labels]]."""
    tables = json.load(open(rel("driftwood", "schema.dict.json")))["tables"]
    if not tables:
        sys.exit("build: driftwood/schema.dict.json has no tables, refusing to print a zero")
    order, rows = list(DOMAINS), []
    for t in tables:
        parts = t["resource"].split(".")
        domain = parts[2] if parts[:2] == ["Samen", "Scopes"] else parts[1]
        if domain not in DOMAINS:
            sys.exit("build: no name for the catalog domain %r, add it to DOMAINS" % domain)
        fields = [f["label"].replace("Cdl", "CDL").replace("Totp", "TOTP") for f in t["fields"] if f["pii"]]
        rows.append((order.index(domain), -len(fields), t["resource"], [DOMAINS[domain], t["label"], fields]))
    return [r[3] for r in sorted(rows, key=lambda r: r[:3])]


def values():
    app, framework = loc(["driftwood/lib/**/*.ex"])[0], loc(["samen_core/lib/**/*.ex", "samen_web/lib/**/*.ex"])[0]
    pct, tables, js = 100 * app / (app + framework), data_map(), read("screens.js")
    return {
        "SCREENS_JS": js.replace("/*MAP*/[]", json.dumps(tables, separators=(",", ":"))),
        "SCREENS_CSS": screens_css(js),
        "SABOTAGES": fmt(count("scripts/sabotages/*.patch")),
        "ADRS": str(count("docs/adr/ADR-*.md")),
        "TEST_FILES": fmt(test_files()),
        "VERIFIERS": str(count("samen_core/lib/mix/tasks/samen.verify.*.ex")),
        "GEN_GATE_STEPS": gen_gate_steps(),
        "MUT_CORPUS_TARGETS": claude_md_count("corpus_targets"),
        "MUT_CORPUS_MUTANTS": claude_md_count("corpus_mutants"),
        "DW_LOC": fmt(app),
        "FW_LOC": fmt(framework),
        "DW_PCT": "%.1f" % pct,
        "DW_PCT_ROUND": "%.0f" % pct,
        "DM_PII_TABLES": str(sum(1 for t in tables if t[2])),
    }


def render(vals):
    html = read("page.html")
    for k, v in vals.items():
        html = html.replace("{{%s}}" % k, v)
    left = sorted(set(re.findall(r"\{\{([A-Z_]+)\}\}", html)))
    if left:
        sys.exit("build: unfilled placeholder(s): " + ", ".join(left))
    return html


def main(argv):
    vals = values()
    html = render(vals)
    if argv[:1] == ["--check"]:
        if html != open(rel("index.html")).read():
            print("LANDING: index.html is stale — run: python3 site/landing/build.py")
            return 1
        print("LANDING: OK (index.html matches site/landing/ and the tree's counts)")
        return 0
    out = argv[0] if argv else rel("index.html")
    with open(out, "w") as f:
        f.write(html)
    print("LANDING: wrote %s (%d KB) · %s" % (out, len(html) // 1024,
          " · ".join("%s=%s" % kv for kv in vals.items() if not kv[0].startswith("SCREENS_"))))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
