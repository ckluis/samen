#!/usr/bin/env python3
"""scripts/break_regions.py - what a change reaches inside a file, for scripts/break_tiers.py (ADR-053 section 9). Library only.

`regions(path, old, new, hunks)` answers with line ranges of the NEW text, or None for "the whole file":
  Elixir    the function (every clause of its name) or the innermost DSL block around a changed line. The whole file when that line is
            a module attribute, a use / import / alias line, a macro, any other statement directly in the module, the module's first
            or last line, or when the block it was in is gone. Decided more closely, because nothing else can depend on the line:
            a comment, @moduledoc, @doc, @spec, @impl, @type reach their own lines; an added or removed alias, attribute or function
            reaches its own lines when the other version of the code does not mention its name; a `require` reaches its own line.
  Python    the function or method around the line; shell: the function; *.conf: the [section]. Elsewhere in these files, and in
            every other file: the changed lines and MARGIN lines on each side.
  A file that is new or gone, or whose layout this module cannot follow: the whole file. "Cannot tell" is never "nothing".

`reached_tests(old, new, hunks)` answers which tests of a test file the change can alter: a predicate over a named test, or None for
"every test". `patch_lines(patch_text, path, text)` answers where a sabotage edits that text now, or None when its place is not found.
"""
import ast
import re

MARGIN = 10
WHOLE = None


class Unreadable(Exception):
    pass


# -- Elixir, read by its formatted layout -----------------------------------------------------------------------------------------
CLOSER = re.compile(r"^(end\b|else\b|rescue\b|catch\b|after\b|[)\]}]|\|>|<>|\+\+|&&|\|\||and\b|or\b|=>|->|\|)")
CONTAINER = re.compile(r"^(defmodule|defimpl|defprotocol)\b")
FUNCTION = re.compile(r"^defp?\s+([a-z_][\w]*[?!]?|[^\w\s(]+)")
QUIET = re.compile(r"^(#|@(moduledoc|doc|typedoc|spec|impl|type|typep|opaque|external_resource)\b|require\s+[\w.]+$)")
ATTRIBUTE = re.compile(r"^@([a-z_]\w*[?!]?)\s")
RESERVED = {"after_compile", "after_verify", "before_compile", "behaviour", "callback", "compile", "derive", "deprecated", "dialyzer",
            "enforce_keys", "fallback_to_any", "macrocallback", "nifs", "on_definition", "on_load", "optional_callbacks", "vsn"}


class Node(object):
    def __init__(self, start, header):
        self.start, self.end, self.header, self.kids = start, start, header, None


def heredoc_mask(lines):
    """True for a line that begins inside a triple-quoted text."""
    mask, quote = [], None
    for l in lines:
        mask.append(quote is not None)
        for m in re.finditer(r'"""|\'\'\'', l):
            if quote is None:
                quote = m.group(0)
            elif m.group(0) == quote:
                quote = None
    if quote:
        raise Unreadable("an open heredoc")
    return mask


def statements(lines, mask, lo, hi, indent):
    out = []
    for i in range(lo, hi):
        body = lines[i].strip()
        if mask[i]:
            if not out:
                raise Unreadable("line %d" % (i + 1))
            out[-1].end = i
            continue
        if not body:
            continue
        at = len(lines[i]) - len(lines[i].lstrip(" "))
        if at < indent:
            raise Unreadable("line %d is outside its block" % (i + 1))
        if at == indent and not CLOSER.match(body):
            out.append(Node(i, body))
        elif not out:
            raise Unreadable("line %d continues nothing" % (i + 1))
        else:
            out[-1].end = i
    for n in out:
        head = lines[n.start].rstrip()
        if n.header[0] != "#" and re.search(r"\bdo$", head) and not re.match(r"^(def|defp|defmacro|defmacrop)\b", n.header):
            if lines[n.end] != " " * indent + "end" or n.end == n.start:
                raise Unreadable("the block at line %d has no plain end" % (n.start + 1))
            n.kids = statements(lines, mask, n.start + 1, n.end, indent + 2)
    return out


def word(name, text):
    return re.search(r"(?<![\w.@])%s(?![\w])" % re.escape(name), text) is not None


class Elixir(object):
    def __init__(self, text):
        self.lines = text.split("\n")
        self.mask = heredoc_mask(self.lines)
        self.top = statements(self.lines, self.mask, 0, len(self.lines), 0)
        self.index, self.aliases, self.every = {}, {}, []
        self._walk(self.top, (), True)
        skip = set(i for n, _p, _c in self.every if n.header.startswith("alias ") or QUIET.match(n.header) for i in range(n.start, n.end + 1))
        self.code = "\n".join(l for i, l in enumerate(self.lines) if i not in skip and (self.mask[i] or not l.lstrip().startswith("#")))  # with ~H

    def _walk(self, nodes, path, container):
        for n in nodes:
            self.every.append((n, path, container))
            f = FUNCTION.match(n.header)
            key = path + (("def " + f.group(1)) if f else n.header,)
            if f or n.kids is not None:
                self.index.setdefault(key, []).append((n.start + 1, n.end + 1))
            if n.header.startswith("alias "):
                self._alias(" ".join(l.strip() for l in self.lines[n.start:n.end + 1]))
            if n.kids is not None:
                self._walk(n.kids, key, bool(CONTAINER.match(n.header)))

    def _alias(self, text):
        m = re.match(r"^alias ([\w.]+?)(?:\.\{([^}]*)\})?(?:, as: (\w+))?$", text)
        if not m:
            self.aliases[text] = None  # a form this module does not read: never equal to another file's, so the whole file
            return
        base, many, name = m.groups()
        for full in ([base + "." + x.strip() for x in many.split(",") if x.strip()] if many else [base]):
            self.aliases[name or full.rsplit(".", 1)[-1]] = full

    def text(self, node):
        return "\n".join(self.lines[node.start:node.end + 1])

    def place(self, line):
        """-> (kind, key, node): "own" (no behaviour), "at" (inside the block `key`), "stmt" (a statement directly in a module, or
        outside every module, or a module's own first or last line)."""
        nodes, path, container, n = self.top, (), True, None
        if self.lines[line - 1].lstrip().startswith("#") and not self.mask[line - 1]:
            return ("own", (), None)
        while True:
            above, n = n, next((x for x in nodes if x.start + 1 <= line <= x.end + 1), None)
            if n is None:
                return ("stmt" if container else "at", path, above)
            if QUIET.match(n.header):
                return ("own", path, n)
            f = FUNCTION.match(n.header)
            if f and container:
                return ("at", path + ("def " + f.group(1),), n)
            if n.kids is None:
                return ("stmt" if container else "at", path, n)
            path += (n.header,)
            is_mod = bool(CONTAINER.match(n.header))
            if line in (n.start + 1, n.end + 1):
                return ("stmt" if is_mod else "at", path, n)
            nodes, container = n.kids, is_mod


def same_aliases(o, n):
    """The alias lines differ only in names the other version's code does not mention."""
    for name in set(o.aliases) | set(n.aliases):
        a, b = o.aliases.get(name, ""), n.aliases.get(name, "")
        if a != b and (a is None or b is None or (a and b) or word(name, n.code if a else o.code)):
            return False
    return True


def unmentioned(place, other):
    """A statement of one version that nothing in the `other` version can depend on: an attribute or a function by its name."""
    kind, key, node = place
    if kind == "at":
        return key[-1].startswith("def ") and not re.search(r"(?<!\w)%s(?![\w?!])" % re.escape(key[-1][4:]), other.code)
    m = ATTRIBUTE.match(node.header) if node else None
    return bool(m) and m.group(1) not in RESERVED and not re.search(r"@%s(?![\w?!])" % re.escape(m.group(1)), other.code)


def changed_places(o, n, hunks):
    """Every changed line that holds something: (line, its side is the new one, its place, this version, the other version)."""
    for (a, ac, b, bc) in hunks:
        for tree, other, first, count in ((o, n, a, ac), (n, o, b, bc)):
            for line in range(first, first + count):
                if tree.lines[line - 1].strip():
                    p = tree.place(line)
                    if p[0] != "own" or tree is n:
                        yield line, tree is n, p, tree, other


def elixir_regions(old, new, hunks):
    o, n = Elixir(old), Elixir(new)
    out, aliases = [], same_aliases(o, n)
    for line, is_new, p, _tree, other in changed_places(o, n, hunks):
        kind, key, node = p
        if kind == "own" or (kind == "stmt" and ((aliases and node and node.header.startswith("alias ")) or unmentioned(p, other))):
            if is_new:
                out.append((line, line))
            continue
        if kind == "stmt":
            return WHOLE
        if key not in n.index and unmentioned(p, n):
            continue  # a function that is gone, and that no code here names: its callers changed too
        while key not in n.index:  # the innermost block around it that still exists
            key = key[:-1]
            if not key or CONTAINER.match(key[-1]):
                return WHOLE
        out += n.index[key]
    return out


# -- a test file ------------------------------------------------------------------------------------------------------------------
TEST = re.compile(r'^(?:test|property)\s+"((?:[^"\\]|\\.)*)"')
DESCRIBE = re.compile(r'^describe\s+"((?:[^"\\]|\\.)*)"')


def tests_of(tree):
    """[(full name, the module's name, its node)]"""
    out = []
    for n, path, _c in tree.every:
        m = TEST.match(n.header)
        if m:
            d = next((DESCRIBE.match(h).group(1) + " " for h in reversed(path) if DESCRIBE.match(h)), "")
            out.append((d + m.group(1), path[:1], n))
    return out


def reached_tests(old, new, hunks):
    """An edit inside a test reaches that test. An edit of a helper or an attribute reaches the tests that name it, directly or through
    another helper. An edit of a setup, a tag of the module, a use or an import reaches every test of the file. A test, a helper or a
    module that is only added reaches nothing that was there. A test nobody can find in the old file is always reached."""
    if old is None or new is None or not hunks:
        return None
    try:
        o, n = Elixir(old), Elixir(new)
        was, now = tests_of(o), tests_of(n)
        before = set(name for name, _m, _n in was)
        old_modules = set(p.header for p in o.top)
        hit, names, aliases = set(), set(), same_aliases(o, n)
        for line, is_new, p, tree, other in changed_places(o, n, hunks):
            kind, key, node = p
            if kind == "own" or (is_new and key and key[0] not in old_modules):
                continue
            inside = [name for name, _m, t in (now if is_new else was) if t.start + 1 <= line <= t.end + 1]
            if inside:
                if any("#{" in x for x in inside):
                    return None
                hit |= set(inside)
                continue
            if node is None:
                return None
            if node.header.startswith("@tag"):  # it belongs to the test under it
                nxt = [name for name, _m, t in (now if is_new else was) if t.start + 1 > line]
                hit |= set(nxt[:1])
                continue
            m = ATTRIBUTE.match(node.header)
            if key and key[-1].startswith("def "):
                names.add(key[-1][4:])
            elif m and m.group(1) not in RESERVED and m.group(1) not in ("moduletag", "describetag"):
                names.add("@" + m.group(1))
            elif not (aliases and node.header.startswith("alias ")):
                return None
        names = set(x for x in names if any(mentions(t.code, x) for t in (o,)))  # new names: only new code can use them
        grown = True
        while grown:  # helpers that use a changed helper
            grown = False
            for tree in (o, n):
                for node, path, container in tree.every:
                    if node.header[:1] == "#" or TEST.match(node.header) or CONTAINER.match(node.header) or DESCRIBE.match(node.header):
                        continue
                    if any(TEST.match(h) for h in path):
                        continue  # a line of a test: that test alone, counted below
                    f, a = FUNCTION.match(node.header), ATTRIBUTE.match(node.header)
                    me = f.group(1) if f else "@" + a.group(1) if a else None
                    if me in names or not any(mentions(tree.text(node), x) for x in names):
                        continue
                    if me is None:
                        return None  # a setup, or anything else that runs for every test
                    names.add(me)
                    grown = True
    except (Unreadable, IndexError, RecursionError):
        return None
    hit |= set(name for name, _m, t in was if any(mentions(o.text(t), x) for x in names))
    hit |= set(name for name, _m, t in now if any(mentions(n.text(t), x) for x in names))

    def test(must_fail):
        return not any(must_fail in t for t in before) or any(must_fail in t for t in hit & before)
    return test


def mentions(text, name):
    return re.search(r"(?<![\w@])%s(?![\w?!])" % re.escape(name), text) is not None


# -- the other files --------------------------------------------------------------------------------------------------------------
def blocks_of(path, text):
    """The named blocks of a Python, shell or manifest file: [(name, first line, last line)]."""
    lines = text.split("\n")
    out = []
    if path.endswith(".py"):
        try:
            tree = ast.parse(text)
        except (SyntaxError, ValueError):
            raise Unreadable("not Python")

        def walk(body, pre):
            for i, n in enumerate(body):
                if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    first = min([n.lineno] + [d.lineno for d in n.decorator_list])
                    out.append((pre + n.name, first, n.end_lineno))
                elif isinstance(n, ast.ClassDef):
                    walk(n.body, pre + n.name + ".")
        walk(tree.body, "")
    elif path.endswith(".sh") or text.startswith("#!/usr/bin/env bash") or text.startswith("#!/bin/bash"):
        cur = None
        for i, l in enumerate(lines, 1):
            m = re.match(r"^([A-Za-z_]\w*)\(\)\s*\{(.*)$", l)
            if cur is None and m:
                cur = (m.group(1), i)
                if re.search(r"\}\s*(#.*)?$", m.group(2)):
                    out.append((cur[0], i, i))
                    cur = None
            elif cur and l.startswith("}"):
                out.append((cur[0], cur[1], i))
                cur = None
    elif path.endswith(".conf"):
        heads = [(i, l) for i, l in enumerate(lines, 1) if re.match(r"^\[.+\]$", l)] + [(len(lines) + 1, "")]
        out = [(h, i, heads[k + 1][0] - 1) for k, (i, h) in enumerate(heads[:-1])]
    return out


def other_regions(path, old, new, hunks):
    ob, nb = blocks_of(path, old), blocks_of(path, new)
    last = new.count("\n") + 1
    out = []
    for (a, ac, b, bc) in hunks:
        loose = False
        for blocks, first, count in ((ob, a, ac), (nb, b, bc)):
            for line in range(first, first + count):
                name = next((n for n, s, e in blocks if s <= line <= e), None)
                hit = [(s, e) for n, s, e in nb if n == name]
                out += hit
                loose = loose or not hit
        if loose or not (ac or bc):
            out.append((max(1, b - MARGIN), min(last, b + max(bc, 1) - 1 + MARGIN)))
    return out


def regions(path, old, new, hunks):
    if old is None or new is None or not hunks:
        return WHOLE
    try:
        r = elixir_regions(old, new, hunks) if re.search(r"\.exs?$", path) else other_regions(path, old, new, hunks)
    except (Unreadable, IndexError, RecursionError):
        return WHOLE  # cannot tell
    return None if r is WHOLE else sorted(set(r))


def overlap(region, lines):
    """Does a set of lines meet a region? Either side unknown: yes."""
    if region is WHOLE or lines is None:
        return True
    return any(s <= l <= e for s, e in region for l in lines)


# -- diffs and patches ------------------------------------------------------------------------------------------------------------
HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def split_diff(text):
    """A git diff -> {path: its lines after the +++ line}; a deleted file is under its old name."""
    out, cur, minus, body = {}, None, None, False
    for l in text.split("\n"):
        if l.startswith("diff --git "):
            cur, minus, body = None, None, False
        elif not body and l.startswith("--- "):
            minus = l[4:].split("\t")[0]
        elif not body and l.startswith("+++ "):
            p = l[4:].split("\t")[0]
            p = minus if p == "/dev/null" else p
            cur = out.setdefault(p[2:] if p[:2] in ("a/", "b/") else p, [])
            body = True
        elif cur is not None:
            cur.append(l)
    return out


def hunks_of(lines):
    out = []
    for l in lines:
        m = HUNK.match(l)
        if m:
            a, ac, b, bc = m.groups()
            out.append((int(a), 1 if ac is None else int(ac), int(b), 1 if bc is None else int(bc)))
    return out


def patch_lines(patch_text, path, text):
    if text is None:
        return None
    have = text.split("\n")
    out, hunk = set(), None
    todo = []
    for l in split_diff(patch_text).get(path, []):
        m = HUNK.match(l)
        if m:
            hunk = (int(m.group(1)), [])
            todo.append(hunk)
        elif hunk is not None and l[:1] in (" ", "-", "+"):
            hunk[1].append(l)
        elif hunk is not None and l == "":
            hunk[1].append(" ")
    if not todo:
        return None
    for start, body in todo:
        while body and body[-1] == " ":  # the patch file's own last newline
            body.pop()
        pre = [l[1:] for l in body if l[0] != "+"]
        at = [i for i in range(len(have) - len(pre) + 1) if have[i:i + len(pre)] == pre] if pre else []
        if not at:
            return None
        i = min(at, key=lambda k: abs(k + 1 - start)) + 1
        for l in body:
            if l[0] == "+":
                out |= {max(1, i - 1), i}
            else:
                if l[0] == "-":
                    out.add(i)
                i += 1
    return out
