#!/usr/bin/env python3
"""third-party-notices.py — the license notices CodeTracer must reproduce, made
from what it ships, and the check that keeps them complete.

The About CodeTracer dialog's Licenses section shows
`resources/third-party-notices.json`. This script writes that file and checks
it.

WHAT IS SHIPPED (the inventory)
-------------------------------
The inventory is read from the lock files and the tree, never typed by hand:

* Rust crates: every package in the Cargo.lock of each Rust program a
  CodeTracer release carries (CARGO_LOCKS below): the replay server, the
  session manager, the plugin host's engine, and the GPUI and zgui shims the
  two native windows load. A sibling's lock that is not checked out beside
  this repository is reported NOT ASSESSED by name.
* npm packages: the production dependency closure of
  `node-packages/package.json` through `node-packages/yarn.lock` (the
  desktop's and the web build's `node_modules`). Development dependencies are
  not shipped and are not in it.
* Everything without a lock file — the Nim runtime, the Nim libraries under
  `libs/` (git submodules) and beside this repository (`repro.lock`), the
  files vendored under `src/public/third_party/` and the fonts — is declared
  in `scripts/third-party-notices.toml`. The check makes sure that file names
  EVERY submodule, every `repro.lock` repository and every vendored file, so
  a new one cannot slip past it unclassified.

WHAT IS WRITTEN (generate)
--------------------------
For each shipped component: its name, version, SPDX license expression and
its notice — the copyright lines its license files carry and the text of its
NOTICE file, where it has one. The full text of each license is written once
(`licenseTexts`), as the commonest text of that license among the shipped
components. A component whose license this file has no text for (a custom
license, an expression naming an unknown identifier) carries its license
files verbatim in its notice instead. A component whose license files name
only Metacraft Labs as copyright holder is CodeTracer's own and is listed in
`firstParty`, with no notice.

`generate` needs the sources: `cargo metadata` (run in the dev shell; it
downloads what the registry cache lacks) and an installed `node_modules`
(`--node-modules`, e.g. the Nix `node-modules-derivation` the desktop ships).

THE CHECK (check)
-----------------
`check` needs nothing but the tree: every component of the inventory must be
an entry of the notices file or one of its `firstParty` components, every
entry must be well formed (name, version, license and either a known license
text or a verbatim notice), and the declarations file must cover every
submodule, repository and vendored file. A dependency added to a lock file
without regenerating the notices fails it by name.

Run:  python3 scripts/third-party-notices.py check
      python3 scripts/third-party-notices.py generate --node-modules DIR
Exit: 0 clean, 1 incomplete or malformed, 2 could not run.
"""

import argparse
import collections
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join("resources", "third-party-notices.json")
DECLARATIONS = os.path.join("scripts", "third-party-notices.toml")
SCHEMA = "codetracer.third-party-notices.v1"

CARGO_LOCKS = [
    # (lock file, what ships it). Paths are relative to this repository; a
    # `../` path is a sibling checkout.
    ("src/db-backend/Cargo.lock", "replay-server"),
    ("src/backend-manager/Cargo.lock", "session-manager"),
    ("src/plugin-host/engine/Cargo.lock", "ct-plugin-host"),
    ("../isonim-gpui/rust/Cargo.lock", "the GPUI window's shim"),
    ("../isonim-zgui/rust/Cargo.lock", "the zgui window's shim"),
]
YARN_LOCK = "node-packages/yarn.lock"
PACKAGE_JSON = "node-packages/package.json"

LICENSE_FILE_RE = re.compile(
    r"^(LICEN[CS]E|COPYING|COPYRIGHT|NOTICE|UNLICENSE|LICENSE-|LICENCE-)", re.I)
NOTICE_FILE_RE = re.compile(r"^NOTICE", re.I)
COPYRIGHT_RE = re.compile(
    # A line that STATES a copyright: "Copyright" then a year, a "(c)" / "©",
    # a bracketed year, or a capitalised name that is not one of the words the
    # license bodies themselves begin such lines with; or "(c)" / "©" then a
    # year or a name. Never an all-capitals word ("COPYRIGHT HOLDERS BE LIABLE").
    r"^(?:(?i:copyright)\b\s*(?:\((?i:c)\)|©|\[|\d|"
    r"(?!(?:Holders?|Notice|License|Law|Owner|Statement|And|Or|Of|On|Is|The\s+above)\b)"
    r"(?![A-Z]{2,}\b)[A-Z])|(?:\((?i:c)\)|©)\s*(?:\d|\[|(?!You\b)[A-Z]))")
TEMPLATE_RE = re.compile(r"\[yyyy\]|\[name of copyright owner\]|<year>|\{year\}|\{fullname\}|"
                         r"^\(c\) You |free software foundation|copyright law|"
                         r"<copyright holders?>|\{yyyy\}|\{name of copyright owner\}|"
                         r"copyright notice|copyright holders? |copyright owner|"
                         r"copyright license|copyright statement", re.I)
SPDX_SPLIT_RE = re.compile(r"[\s()]+|/")
SPDX_OPERATORS = {"OR", "AND", "WITH", ""}


def fail(msg):
    print("third-party-notices: " + msg, file=sys.stderr)
    sys.exit(2)


def rel(*parts):
    return os.path.normpath(os.path.join(ROOT, *parts))


# ---------------------------------------------------------------------------
# The inventory
# ---------------------------------------------------------------------------

Key = collections.namedtuple("Key", "ecosystem name version")


def cargo_inventory():
    """{Key: [where]} for every package of every shipped Cargo.lock; and the
    locks that could not be read."""
    found, missing = {}, []
    for path, what in CARGO_LOCKS:
        full = rel(path)
        if not os.path.exists(full):
            missing.append(path)
            continue
        with open(full, "rb") as f:
            lock = tomllib.load(f)
        for p in lock.get("package", []):
            k = Key("cargo", p["name"], p["version"])
            found.setdefault(k, []).append(what)
    return found, missing


def parse_yarn_berry(text):
    """{descriptor: {"version", "dependencies": {name: range}}} for a yarn
    berry (v8) lock file. Every descriptor of a multi-descriptor key maps to
    the same entry."""
    entries = {}
    cur = None
    section = None
    for raw in text.splitlines():
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        line = raw.strip()
        if indent == 0:
            key = line.rstrip(":")
            if key == "__metadata":
                cur = None
                continue
            if key.startswith('"') and key.endswith('"'):
                key = key[1:-1]
            cur = {"version": "", "resolution": "", "dependencies": {}}
            for d in key.split(", "):
                entries[d.strip().strip('"')] = cur
            section = None
        elif cur is None:
            continue
        elif indent == 2:
            name, _, value = line.partition(":")
            value = value.strip().strip('"')
            section = name if not value else None
            if name in ("version", "resolution"):
                cur[name] = value
        elif indent == 4 and section in ("dependencies", "optionalDependencies"):
            # `"@scope/name": "npm:^1"` or `name: "npm:^1"`.
            m = re.match(r'^"?([^"]+?)"?:\s*"?(.*?)"?$', line)
            if m:
                cur["dependencies"][m.group(1)] = m.group(2)
    return entries


def npm_inventory():
    """{Key: [where]}: the production dependency closure of package.json."""
    with open(rel(PACKAGE_JSON)) as f:
        pkg = json.load(f)
    with open(rel(YARN_LOCK)) as f:
        entries = parse_yarn_berry(f.read())
    root = None
    for d, e in entries.items():
        if d.endswith("@workspace:."):
            root = e
    if root is None:
        fail(YARN_LOCK + " has no workspace entry")
    found = {}
    todo = []
    for name in sorted(pkg.get("dependencies", {})):
        rng = root["dependencies"].get(name)
        if rng is None:
            fail(name + " is a dependency in " + PACKAGE_JSON +
                 " but not in the lock's workspace entry")
        todo.append((name, rng))
    seen = set()
    while todo:
        name, rng = todo.pop()
        desc = name + "@" + rng
        if desc in seen:
            continue
        seen.add(desc)
        e = entries.get(desc)
        if e is None:
            fail("no lock entry for " + desc + " in " + YARN_LOCK)
        # The package's own name: an alias (`strip-ansi-cjs@npm:strip-ansi@^6`)
        # installs `strip-ansi` under another directory name.
        real = re.match(r"^(@?[^@]+)@", e["resolution"])
        k = Key("npm", real.group(1) if real else name, e["version"])
        found.setdefault(k, []).append("the desktop and web bundles")
        for dn, dr in e["dependencies"].items():
            todo.append((dn, dr))
    return found


def load_declarations():
    with open(rel(DECLARATIONS), "rb") as f:
        return tomllib.load(f)


def submodule_commit(path):
    r = subprocess.run(["git", "-C", ROOT, "ls-files", "-s", "--", path],
                       capture_output=True, text=True)
    for line in r.stdout.splitlines():
        mode, sha, _ = line.split(None, 2)
        if mode == "160000":
            return sha[:12]
    fail(path + " is declared as a submodule but is not one")


def component_key(c):
    version = c["version"]
    if version == "submodule":
        version = submodule_commit(c["path"])
    return Key(c.get("ecosystem", "vendored"), c["name"], version)


def lock_repositories():
    """{name: revision} over repro.lock and the siblings lock (repro.lock wins)."""
    out = {}
    for lock in ("ci/test/siblings/repro.lock", "repro.lock"):
        text = open(rel(lock)).read()
        for m in re.finditer(r'name = "([^"]+)", (?:self = "true", )?coord_kind = "vcs", '
                             r'url = "[^"]+", revision = "([0-9a-f]+)"', text):
            if m.group(1) != "codetracer":
                out[m.group(1)] = m.group(2)
    return out


def sibling_components(decl):
    """The third-party sibling repositories, as components."""
    revs = lock_repositories()
    out = []
    for name, expr in decl.get("siblings", {}).get("third_party", {}).items():
        if name not in revs:
            fail(name + " is declared a third-party sibling but no lock pins it")
        d = os.path.join("..", name)
        files = [os.path.join(d, f) for f in sorted(os.listdir(rel(d)))
                 if LICENSE_FILE_RE.match(f)] if os.path.isdir(rel(d)) else []
        out.append({"name": name, "version": revs[name][:12], "ecosystem": "nim",
                    "path": d, "license": expr, "license_files": files,
                    "sibling": True})
    return out


def declared_components(decl):
    return [c for c in decl.get("component", []) + sibling_components(decl)
            if c.get("shipped", True)]


def declared_inventory(decl):
    found = {}
    for c in declared_components(decl):
        found.setdefault(component_key(c), []).append(c.get("path", ""))
    return found


def coverage_problems(decl):
    """What the declarations file fails to classify."""
    problems = []
    declared_paths = set()
    for c in decl.get("component", []):
        declared_paths.add(c.get("path", ""))
        declared_paths |= set(c.get("covers", []))
    declared_paths |= set(decl.get("not_shipped", {}).get("paths", []))
    declared_paths |= set(decl.get("not_shipped", {}).get("first_party_paths", []))
    # Submodules.
    gm = rel(".gitmodules")
    if os.path.exists(gm):
        for m in re.finditer(r"^\s*path\s*=\s*(\S+)", open(gm).read(), re.M):
            if m.group(1) not in declared_paths:
                problems.append("submodule " + m.group(1) + " is not declared "
                                "in " + DECLARATIONS)
    # Vendored files.
    vendored = subprocess.run(
        ["git", "-C", ROOT, "ls-files", "-s", "src/public/third_party",
         "src/public/resources/fonts"], capture_output=True, text=True)
    if vendored.returncode != 0:
        fail("git ls-files failed: " + vendored.stderr.strip())
    tops = set()
    for line in vendored.stdout.splitlines():
        mode, _, _, path = line.split(None, 3)
        if mode == "120000":
            continue  # a link into node_modules: an npm package
        parts = path.split("/")
        tops.add("/".join(parts[:4]) if parts[2] == "third_party" else path)
    for t in sorted(tops):
        if not any(t == p or t.startswith(p + "/") for p in declared_paths):
            problems.append("vendored " + t + " is not declared in " +
                            DECLARATIONS)
    # Sibling repositories.
    sd = decl.get("siblings", {})
    sib = set(sd.get("first_party", [])) | set(sd.get("not_shipped", [])) | \
        set(sd.get("third_party", {}))
    for name in sorted(lock_repositories()):
        if name not in sib:
            problems.append("repository " + name + " (repro.lock) is not "
                            "declared in " + DECLARATIONS)
    return problems


def inventory():
    cargo, missing = cargo_inventory()
    inv = {}
    for part in (cargo, npm_inventory(), declared_inventory(load_declarations())):
        for k, v in part.items():
            inv.setdefault(k, []).extend(v)
    return inv, missing


# ---------------------------------------------------------------------------
# Generating
# ---------------------------------------------------------------------------

def spdx_ids(expr):
    """The license identifiers an SPDX expression names; `X WITH Y` (a license
    with an exception, whose text is one file) is one identifier."""
    expr = re.sub(r"\s+WITH\s+", "_WITH_", expr or "")
    return [t.replace("_WITH_", " WITH ") for t in SPDX_SPLIT_RE.split(expr)
            if t not in SPDX_OPERATORS]


COPYLEFT_RE = re.compile(r"^(A?GPL|LGPL|MPL|EPL|CDDL|EUPL)", re.I)


def alternatives(expr):
    """The top-level `OR` alternatives of an SPDX expression (an npm `A/B`
    counts as `A OR B`), each as its license identifiers."""
    expr = (expr or "").strip()
    while expr.startswith("(") and expr.endswith(")") and \
            _balanced(expr[1:-1]):
        expr = expr[1:-1].strip()
    parts, depth, cur = [], 0, ""
    tokens = re.split(r"(\(|\)|\s+OR\s+|/)", expr)
    for t in tokens:
        if t is None or t == "":
            continue
        if t == "(":
            depth += 1
        elif t == ")":
            depth -= 1
        if depth == 0 and (t.strip() == "OR" or t == "/"):
            parts.append(cur)
            cur = ""
        else:
            cur += t
    parts.append(cur)
    return [spdx_ids(p) for p in parts if spdx_ids(p)]


def _balanced(s):
    depth = 0
    for ch in s:
        depth += {"(": 1, ")": -1}.get(ch, 0)
        if depth < 0:
            return False
    return depth == 0


def chosen_ids(expr, texts):
    """The license identifiers CodeTracer takes a component under: the first
    alternative of its expression whose texts are all known and none of which
    is copyleft, else the first whose texts are all known; None if none is."""
    alts = alternatives(expr)
    for alt in alts:
        if all(i in texts for i in alt) and not any(COPYLEFT_RE.match(i) for i in alt):
            return alt
    for alt in alts:
        if all(i in texts for i in alt):
            return alt
    return None


def license_files(d):
    try:
        names = sorted(os.listdir(d))
    except OSError:
        return []
    return [os.path.join(d, n) for n in names
            if LICENSE_FILE_RE.match(n) and os.path.isfile(os.path.join(d, n))]


def read(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", "replace").replace("\r\n", "\n")


def copyright_lines(text):
    out = []
    for line in text.splitlines():
        s = line.strip().strip("*#/;").strip()
        if COPYRIGHT_RE.search(s) and not TEMPLATE_RE.search(s) and len(s) < 300:
            out.append(s)
    return out


def body_without_copyright(text):
    lines = [l for l in text.strip().splitlines()
             if not (COPYRIGHT_RE.search(l) and not TEMPLATE_RE.search(l))]
    return "\n".join(lines).strip()


def normalized(text):
    return " ".join(text.split())


def file_license_id(filename, ids):
    """Which of `ids` a license file is the text of, by its name
    (`LICENSE-MIT`, `LICENSE-APACHEv2`), or None for a generic name."""
    base = filename.lower()
    hits = [i for i in ids if re.split(r"[-.]", i.lower())[0] in base]
    return hits[0] if len(hits) == 1 else None


class Collected:
    """The components gathered, and the license texts their files carry."""

    def __init__(self):
        self.pending = []
        self.first_party = []
        self.bodies = collections.defaultdict(collections.Counter)

    def add(self, key, license_expr, files, inline_notice="", inline_text=""):
        files = [(os.path.basename(f), read(f)) for f in files]
        if inline_text:
            files.append(("LICENSE", inline_text))
        ids = spdx_ids(license_expr)
        lic = [(n, t, file_license_id(n, ids) if len(ids) > 1 else
                (ids[0] if ids else None))
               for n, t in files if not NOTICE_FILE_RE.match(n)]
        notices = [t.strip() for n, t in files if NOTICE_FILE_RE.match(n) and t.strip()]
        lines = []
        for _, t, _ in lic:
            for l in copyright_lines(t):
                if l not in lines:
                    lines.append(l)
        if key.ecosystem in ("cargo", "npm") and lines and \
                all("metacraft" in l.lower() for l in lines):
            self.first_party.append(key)
            return
        for _, t, i in lic:
            if i is not None:
                self.bodies[i][body_without_copyright(t)] += 1
        self.pending.append((key, license_expr, lic, notices, inline_notice))

    def finish(self):
        texts = {}
        for i, c in self.bodies.items():
            body, _ = max(c.items(), key=lambda kv: (kv[1], -len(kv[0])))
            if body:
                texts[i] = body
        entries = []
        used = set()
        for key, expr, lic, notices, inline_notice in self.pending:
            chosen = chosen_ids(expr, texts)
            parts = []
            if chosen is None:
                # No shared text for this license: its own files, verbatim.
                parts += [t.strip() for _, t, _ in lic if t.strip()]
                if inline_notice and not parts:
                    parts.append(inline_notice.strip())
            else:
                used.update(chosen)
                relevant = [t for _, t, i in lic if i is None or i in chosen]
                lines = []
                for t in relevant:
                    for l in copyright_lines(t):
                        if l not in lines:
                            lines.append(l)
                if inline_notice:
                    parts.append(inline_notice.strip())
                elif lines:
                    parts.append("\n".join(lines))
            parts += [n for n in notices if n not in parts]
            entries.append({"ecosystem": key.ecosystem, "name": key.name,
                            "version": key.version, "license": expr,
                            "notice": "\n\n".join(parts)})
        entries.sort(key=lambda e: (e["name"].lower(), e["version"], e["ecosystem"]))
        self.entries = entries
        self.first_party.sort()
        return {i: t for i, t in texts.items() if i in used}


def cargo_packages():
    """{(name, version): metadata package} over every shipped workspace."""
    out = {}
    for path, _ in CARGO_LOCKS:
        if not os.path.exists(rel(path)):
            continue
        manifest = os.path.join(os.path.dirname(rel(path)), "Cargo.toml")
        r = subprocess.run(["cargo", "metadata", "--format-version", "1",
                            "--locked", "--all-features", "--manifest-path", manifest],
                           capture_output=True, text=True)
        if r.returncode != 0:
            fail("cargo metadata failed for " + manifest + ":\n" + r.stderr[-2000:])
        for p in json.loads(r.stdout)["packages"]:
            out[(p["name"], p["version"])] = p
    return out


def npm_packages(node_modules):
    out = {}
    for dirpath, dirnames, filenames in os.walk(node_modules, followlinks=False):
        parent = os.path.basename(os.path.dirname(dirpath))
        grand = os.path.basename(os.path.dirname(os.path.dirname(dirpath)))
        is_package = parent == "node_modules" or \
            (parent.startswith("@") and grand == "node_modules")
        if "package.json" in filenames and is_package:
            try:
                with open(os.path.join(dirpath, "package.json")) as f:
                    pj = json.load(f)
            except (OSError, ValueError):
                continue
            if "name" in pj and "version" in pj:
                out.setdefault((pj["name"], pj["version"]), (dirpath, pj))
    return out


def npm_from_registry(name, version, cache):
    """A package this platform's node_modules lacks (a macOS-only optional
    dependency and what it pulls in): its license files and package.json, read
    out of the registry's tarball. Nothing in it is executed."""
    base = name.split("/")[-1]
    d = os.path.join(cache, name.replace("/", "__") + "-" + version)
    if not os.path.isdir(d):
        url = "https://registry.npmjs.org/%s/-/%s-%s.tgz" % (name, base, version)
        os.makedirs(d)
        with tempfile.NamedTemporaryFile(suffix=".tgz") as tmp:
            with urllib.request.urlopen(url, timeout=60) as r:
                tmp.write(r.read())
            tmp.flush()
            with tarfile.open(tmp.name) as tar:
                for m in tar.getmembers():
                    parts = m.name.split("/")
                    if m.isfile() and len(parts) == 2 and (
                            parts[1] == "package.json" or
                            LICENSE_FILE_RE.match(parts[1])):
                        with open(os.path.join(d, os.path.basename(parts[1])), "wb") as f:
                            f.write(tar.extractfile(m).read())
    with open(os.path.join(d, "package.json")) as f:
        return d, json.load(f)


def npm_license(pj):
    lic = pj.get("license")
    if isinstance(lic, dict):
        lic = lic.get("type")
    if not lic and isinstance(pj.get("licenses"), list):
        lic = " OR ".join(l.get("type", "") for l in pj["licenses"]
                          if isinstance(l, dict))
    # Free-text spellings some packages use for an SPDX identifier.
    return {"Apache 2.0": "Apache-2.0", "Apache License 2.0": "Apache-2.0",
            "Apache2": "Apache-2.0"}.get(lic or "", lic or "")


def generate(args):
    inv, missing = inventory()
    if missing:
        fail("cannot generate without " + ", ".join(missing) +
             " (check the siblings out beside this repository)")
    decl = load_declarations()
    col = Collected()
    cargo = cargo_packages()
    npm = npm_packages(args.node_modules) if args.node_modules else {}
    problems = []
    components = {component_key(c): c for c in declared_components(decl)}
    for k in sorted(inv):
        if k.ecosystem == "cargo":
            p = cargo.get((k.name, k.version))
            if p is None:
                problems.append("cargo metadata has no " + k.name + " " + k.version)
                continue
            d = os.path.dirname(p["manifest_path"])
            if p.get("source") is None and "/vendor/" not in d and \
                    "/third_party/" not in d:
                col.first_party.append(k)
                continue
            files = license_files(d)
            if p.get("license_file"):
                lf = os.path.join(d, p["license_file"])
                if os.path.isfile(lf) and lf not in files:
                    files.append(lf)
            expr = p.get("license") or ("LicenseRef-" + k.name)
            col.add(k, expr, files)
        elif k.ecosystem == "npm":
            if not npm:
                fail("--node-modules is required to generate npm notices")
            got = npm.get((k.name, k.version))
            if got is None and args.registry_cache:
                try:
                    got = npm_from_registry(k.name, k.version, args.registry_cache)
                except (OSError, ValueError) as e:
                    problems.append("npm %s %s: the registry tarball could not be "
                                    "read: %s" % (k.name, k.version, e))
                    continue
            if got is None:
                problems.append("npm " + k.name + " " + k.version +
                                " is not installed in " + args.node_modules)
                continue
            d, pj = got
            col.add(k, npm_license(pj), license_files(d))
        else:
            c = components[k]
            if c.get("first_party"):
                col.first_party.append(k)
                continue
            files = [rel(f) for f in c.get("license_files", [])]
            for f in files:
                if not os.path.isfile(f):
                    problems.append(k.name + ": no file " + f)
            col.add(k, c["license"], [f for f in files if os.path.isfile(f)],
                    c.get("notice", ""), c.get("license_text", ""))
    texts = col.finish()
    if problems:
        for p in problems:
            print("PROBLEM " + p, file=sys.stderr)
        if not args.allow_problems:
            sys.exit(1)
    write_notices(rel(OUT), col.entries, texts, sorted(set(col.first_party)))


def write_notices(path, entries, texts, first_party):
    """The notices file. A notice many components share (the crates of one
    workspace carry one NOTICE file each) is written once, in `notices`, and
    each entry names it by `noticeId`; one entry per line, so a dependency
    move is a one-line diff."""
    ids, table = {}, {}
    out_entries = []
    for e in entries:
        text = e["notice"]
        nid = ""
        if text:
            if text not in ids:
                ids[text] = "n%d" % (len(ids) + 1)
                table[ids[text]] = text
            nid = ids[text]
        out_entries.append({"ecosystem": e["ecosystem"], "name": e["name"],
                            "version": e["version"], "license": e["license"],
                            "noticeId": nid})
    dump = lambda v: json.dumps(v, ensure_ascii=False, separators=(",", ":"))
    lines = ["{", '"schema":%s,' % dump(SCHEMA),
             '"generator":"scripts/third-party-notices.py",', '"entries":[']
    lines += [dump(e) + ("," if i + 1 < len(out_entries) else "")
              for i, e in enumerate(out_entries)]
    lines += ["],", '"notices":%s,' % dump(table),
              '"licenseTexts":%s,' % dump(dict(sorted(texts.items()))),
              '"firstParty":[']
    fp = [{"ecosystem": k.ecosystem, "name": k.name, "version": k.version}
          for k in first_party]
    lines += [dump(k) + ("," if i + 1 < len(fp) else "") for i, k in enumerate(fp)]
    lines += ["]", "}"]
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")
    print("wrote %s: %d entries, %d notices, %d license texts, %d first-party, "
          "%d bytes" % (path, len(out_entries), len(table), len(texts), len(fp),
                        os.path.getsize(path)))


def entry_notice(doc, e):
    """An entry's notice text: by `noticeId` from the shared table."""
    return doc.get("notices", {}).get(e.get("noticeId", ""), "")


# ---------------------------------------------------------------------------
# Checking
# ---------------------------------------------------------------------------

def check(args):
    notices_path = rel(args.notices or OUT)
    try:
        with open(notices_path) as f:
            doc = json.load(f)
    except (OSError, ValueError) as e:
        print("FAIL the notices file cannot be read: %s" % e)
        return 1
    if doc.get("schema") != SCHEMA:
        print("FAIL %s is not %s" % (notices_path, SCHEMA))
        return 1
    inv, missing = inventory()
    for m in missing:
        print("NOT ASSESSED %s (not checked out beside this repository)" % m)
        if not m.startswith("../"):
            print("FAIL %s is this repository's own lock and is missing" % m)
            return 1
    have = {}
    for e in doc.get("entries", []):
        have[Key(e.get("ecosystem", ""), e.get("name", ""), e.get("version", ""))] = e
    first = {Key(e["ecosystem"], e["name"], e["version"])
             for e in doc.get("firstParty", [])}
    texts = doc.get("licenseTexts", {})
    failures = []
    for k in sorted(inv):
        if k not in have and k not in first:
            failures.append("%s %s %s (shipped by %s) has no disclosure entry" % (
                k.ecosystem, k.name, k.version, ", ".join(sorted(set(inv[k])))))
    for k, e in sorted(have.items()):
        if not (k.ecosystem and k.name and k.version and e.get("license")):
            failures.append("entry %r is missing a field" % (k,))
            continue
        if chosen_ids(e["license"], texts) is None and \
                len(entry_notice(doc, e).strip()) < 40:
            failures.append("%s %s %s: no license text for %s and no verbatim "
                            "notice" % (k.ecosystem, k.name, k.version, e["license"]))
    failures += coverage_problems(load_declarations())
    for f in failures:
        print("FAIL " + f)
    print("third-party-notices: %d shipped components, %d entries, %d first-party, "
          "%d failure(s)" % (len(inv), len(have), len(first), len(failures)))
    return 1 if failures else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("generate")
    g.add_argument("--node-modules", default="")
    g.add_argument("--registry-cache", default="",
                   help="read packages node_modules lacks (another platform's "
                   "optional dependencies) from the npm registry, caching them here")
    g.add_argument("--allow-problems", action="store_true",
                   help="write the file even when a component's sources were "
                   "not found (they are listed, and the check fails on them)")
    c = sub.add_parser("check")
    c.add_argument("--notices", default="",
                   help="check this notices file instead of " + OUT)
    a = ap.parse_args()
    if a.cmd == "generate":
        generate(a)
        return 0
    return check(a)


if __name__ == "__main__":
    sys.exit(main())
