#!/usr/bin/env python3
"""Which hosts can a change affect? Static answer, in about two seconds.

Usage: affected_hosts.py --base REV [--skippable FILE]

Compares the working tree (HEAD) with REV and prints, per host, whether the
change can reach it. REPORT ONLY for now: check.yml prints this and still checks
every host; check-hosts.sh then shouts if a host this called skippable failed.

How: `nix-instantiate --parse` prints every path literal in a file as an
absolute path, so following those from a host's entry points gives the files
it can read. On top of that:

  - packages: pkgs/default.nix is split per attribute, and a package belongs
    to the hosts whose files mention it;
  - modules/nixos: every host loads every module, so a module's own files
    affect all hosts, but the packages it mentions only count for hosts whose
    config mentions the module (option defaults are lazy);
  - flake.lock: compared per root input, and an input belongs to the hosts
    whose files use it;
  - whiskey reads the other hosts' alert rules and syncoid commands
    (nixos/whiskey/services/alerting.nix), so it is added when a change
    mentions those. Its reading the rest of their config adds nothing: a host
    that doesn't evaluate fails its own check;
  - anything it can't place affects every host.

Paths built at runtime are invisible to the parser. The ones that matter
(nixos/<host>, home-manager/<user>) are spelled out in entry_points(); a new
pattern of that kind has to be added there.

Known gap: a new pkgs/ or overlay attribute that shadows a nixpkgs package used
inside nixpkgs only counts for the hosts that mention it by name.
"""

import argparse
import concurrent.futures
import json
import os
import re
import subprocess
import sys

MODULE_LIST = "modules/nixos/default.nix"
PKG_LIST = "pkgs/default.nix"
# Everything here reaches every host. flake.lock and pkgs/default.nix are
# compared piece by piece instead (Repo.lock_hosts, Repo.pkg_list_hosts).
GLOBAL = re.compile(r"(flake\.nix$|patches/|\.forgejo/)")
# Built by oscar-rebuild, never evaluated for a host.
NO_HOST = re.compile(r"phones/")
# What whiskey's alerting.nix reads from the other hosts.
CROSS_HOST_READER = "whiskey-1"
CROSS_HOST = re.compile(r"syncoid|checkAlertRules|services\.bcnelson")


def run(*args, cwd=None, check=True):
    p = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    if check and p.returncode:
        raise RuntimeError(f"{' '.join(args)}: {p.stderr.strip()}")
    return p.stdout


def has_word(word, text):
    return re.search(r"(?<![\w-])" + re.escape(word) + r"(?![\w-])", text)


def split_attrs(src):
    """The two-space-indented `name = ...` attributes of a file, as text."""
    parts = re.split(r"\n  ([\w-]+) = ", src)
    return dict(zip(parts[1::2], parts[2::2]))


def mentions(names, code, roots):
    """Which of names the code uses: as a bare identifier or under roots."""
    found = set(re.findall(r"(?<![\w./'-])([A-Za-z_][\w'-]*)(?!\s*=[^=])(?![\w'-])", code))
    chain = r"(?<![\w.])\(*(?:" + roots + r""")\b\)*((?:\)*\.(?:[\w'-]+|""))+)"""
    for m in re.finditer(chain, code):
        found |= set(re.findall(r"[\w'-]+", m[1]))
    return names & found


def lock_signatures(lock):
    """Root input -> everything it pins, transitively, `follows` resolved."""
    nodes = lock["nodes"]

    def resolve(ref):
        if not isinstance(ref, list):
            return ref
        node = lock["root"]
        for name in ref:
            node = resolve(nodes[node]["inputs"][name])
        return node

    def signature(root):
        seen, stack = {}, [root]
        while stack:
            key = stack.pop()
            if key in seen:
                continue
            inputs = {n: resolve(r) for n, r in nodes[key].get("inputs", {}).items()}
            seen[key] = [nodes[key].get("locked"), nodes[key].get("flake", True), inputs]
            stack += inputs.values()
        # Node names (nixpkgs_3) shift when unrelated inputs change; renumber
        # them in walk order so only real differences count.
        order, stack, out = {}, [root], []
        while stack:
            key = stack.pop()
            if key in order:
                continue
            order[key] = len(order)
            stack += [v for _, v in sorted(seen[key][2].items())]
        for key in order:
            locked, flake, inputs = seen[key]
            out.append([locked, flake, {n: order[v] for n, v in inputs.items()}])
        return json.dumps(out, sort_keys=True)

    return {n: signature(resolve(r)) for n, r in nodes[lock["root"]]["inputs"].items()}


def changed_inputs(old, new):
    a, b = lock_signatures(old), lock_signatures(new)
    return {i for i in a.keys() | b.keys() if a.get(i) != b.get(i)}


class Repo:
    def __init__(self, root):
        self.root = os.path.realpath(root)
        self.files = run("git", "ls-files", "-z", cwd=self.root).split("\0")[:-1]
        self.fileset = set(self.files)
        self.flake = self.read("flake.nix")
        self.outputs = re.sub(r"#.*", "", self.flake.split("outputs =", 1)[1])
        # The phone configurations are not hosts.
        self.outputs = re.sub(r"\n +androidConfigurations = \{.*?\n +\};", "", self.outputs, flags=re.S)
        self.hosts = self.find_hosts()
        self.all = set(self.hosts)
        self.inputs = set(json.loads(self.read("flake.lock"))["nodes"]["root"]["inputs"])

        self.pkgs = split_attrs(self.read(PKG_LIST))
        self.pkg_paths = {a: self.pkg_literals(b) for a, b in self.pkgs.items()}
        self.pkg_deps = {
            a: {x for x in self.pkgs if x != a and has_word(x, b.partition("{")[2])}
            for a, b in self.pkgs.items()
        }

        # sensitive.nix is never read: it is git-crypt data, and only its
        # path matters here.
        nix = [f for f in self.files if f.endswith(".nix") and os.path.basename(f) != "sensitive.nix"]
        with concurrent.futures.ThreadPoolExecutor(8) as ex:
            parsed = dict(zip(nix, ex.map(self.parse, nix)))
        self.unparsed = {f for f, p in parsed.items() if p is None}
        self.code = {f: p[1] for f, p in parsed.items() if p}
        self.paths = {f: p[0] for f, p in parsed.items() if p}
        self.used_pkgs = {f: mentions(set(self.pkgs), c, "pkgs|final|prev|self|super|outputs") for f, c in self.code.items()}
        self.used_inputs = {f: mentions(self.inputs, c, "inputs") for f, c in self.code.items()}

        self.modules = {}
        for name, path in re.findall(r"(\w+) = import (\./[\w./-]+);", self.read(MODULE_LIST)):
            for f in self.expand(os.path.normpath("modules/nixos/" + path)):
                self.modules[f] = name
        self.module_of = {}
        for f in self.code:
            for m in self.modules:
                if f == m or (m.endswith("/default.nix") and f.startswith(m[: -len("default.nix")])):
                    self.module_of[f] = m

        self.reach = {h: self.walk(self.entry_points(h)) for h in self.hosts}
        # A file that won't parse hides what it refers to, so the hosts that
        # can reach one are affected by any change.
        self.blind = {h for h in self.hosts if self.reach[h][0] & self.unparsed}

    def read(self, path):
        with open(os.path.join(self.root, path)) as f:
            return f.read()

    def find_hosts(self):
        """Host name -> the text of its libx.mkHost argument."""
        out = {}
        for m in re.finditer(r'"([\w-]+)" = libx\.mkHost \{', self.outputs):
            depth, i = 1, m.end()
            while depth:
                depth += {"{": 1, "}": -1}.get(self.outputs[i], 0)
                i += 1
            out[m[1]] = self.outputs[m.end() : i]
        if not out:
            raise RuntimeError("no hosts found in flake.nix")
        return out

    def parse(self, path):
        """(path literals, code without strings), or None if it won't parse."""
        p = subprocess.run(
            ["nix-instantiate", "--parse", path], cwd=self.root, capture_output=True, text=True
        )
        if p.returncode:
            return None
        # Not after a quote: the checkout's own path also occurs as a string.
        lits = re.findall(r'(?<!["\w])' + re.escape(self.root) + r"((?:/[A-Za-z0-9._+/@-]*)?)", p.stdout)
        named = re.findall(r'mkPackageOption\)?\s+\(?\w+\)?\s+"([\w-]+)"', p.stdout)
        code = re.sub(r'"(?:\\.|[^"\\])*"', '""', p.stdout, flags=re.S)
        return {x.strip("/") for x in lits}, " ".join(named) + " ; " + code

    def expand(self, path):
        """The files a path literal stands for."""
        if path in self.fileset:
            return [path]
        if path + "/default.nix" in self.fileset:
            return [path + "/default.nix"]
        return [f for f in self.files if path and f.startswith(path + "/")]

    def pkg_literals(self, body):
        found = re.findall(r"(\.\.?/[\w./-]+)", body)
        return [f for x in found for f in self.expand(os.path.normpath("pkgs/" + x))]

    def entry_points(self, host):
        prefix, _, suffix = host.partition("-")
        out = [
            "nixos/default.nix",
            "lib/default.nix",
            MODULE_LIST,
            "overlays/default.nix",
            "home-manager/default.nix",
            f"nixos/{prefix}/default.nix",
            f"nixos/{prefix}/{suffix}.hardware-configuration.nix",
        ]
        args = self.hosts[host]
        users = re.search(r"usernames = \[(.*?)\]", args, re.S)
        for user in re.findall(r'"([\w-]+)"', users[1] if users else ""):
            names = ["default", host, prefix] + (["desktop"] if "desktop =" in args else [])
            out += [f"home-manager/{user}/{n}.nix" for n in names]
        return [f for f in out if f in self.fileset]

    def walk(self, entries):
        """(files, packages) reachable from entries."""
        files, pkgs, stack = set(), set(), list(entries)
        held = {m for m, name in self.modules.items() if m in self.code and has_word(name, self.code[m])}
        while True:
            while stack:
                f = stack.pop()
                # Both of these name everything; they are handled apart.
                if f in files or f in ("flake.nix", PKG_LIST):
                    continue
                files.add(f)
                if f not in self.code:
                    continue
                for path in self.paths[f]:
                    stack += self.expand(path)
                if self.module_of.get(f) in held:
                    continue
                new = list(self.used_pkgs[f])
                while new:
                    a = new.pop()
                    if a not in pkgs:
                        pkgs.add(a)
                        stack += self.pkg_paths[a]
                        new += self.pkg_deps[a]
            users = [
                self.code[f]
                for f in files
                if f in self.code and f not in self.module_of and f != MODULE_LIST and not f.startswith("pkgs/")
            ]
            used = {m for m in held if any(has_word(self.modules[m], c) for c in users)}
            if not used:
                return files, pkgs
            held -= used
            again = {f for f in files if self.module_of.get(f) in used}
            files -= again
            stack += again

    def pkg_hosts(self, name):
        return {h for h in self.hosts if name in self.reach[h][1]} if name in self.pkgs else self.all

    def input_hosts(self, name):
        if name not in self.inputs or has_word(name, self.outputs):
            return self.all
        return {
            h for h in self.hosts if any(name in self.used_inputs.get(f, ()) for f in self.reach[h][0])
        }

    def lock_hosts(self, old, new):
        out = set()
        for i in changed_inputs(json.loads(old), json.loads(new)):
            out |= self.input_hosts(i)
        return out

    def pkg_list_hosts(self, old, new):
        a, b = split_attrs(old), split_attrs(new)
        out = set()
        for name in a.keys() | b.keys():
            if a.get(name) != b.get(name):
                out |= self.pkg_hosts(name)
        # Text outside the attributes changed.
        if old.split("\n  ", 1)[0] != new.split("\n  ", 1)[0]:
            return self.all
        return out

    def file_hosts(self, path, text=""):
        """Hosts a changed file can affect; text is its old and new content."""
        if NO_HOST.match(path):
            return set()
        m = re.match(r"secrets/hosts/([^/]+)/", path)
        if m:
            return {m[1]} & self.all
        if GLOBAL.match(path) or path in self.unparsed or path not in self.fileset:
            return self.all
        out = {h for h in self.hosts if path in self.reach[h][0]}
        if path.startswith("pkgs/"):
            # Sources (Go, Rust...) belong to the packages in their directory.
            top = "/".join(path.split("/")[:2]) + "/"
            owners = [a for a, ps in self.pkg_paths.items() if any(p.startswith(top) or p == path for p in ps)]
            for a in owners:
                out |= self.pkg_hosts(a)
            if owners:
                return out
        if not out:
            return self.all
        if CROSS_HOST.search(text) and CROSS_HOST_READER in self.all:
            out.add(CROSS_HOST_READER)
        return out

    def affected(self, base):
        """Changed file -> hosts it can affect, against revision base."""
        names = run("git", "diff", "--name-only", "--no-renames", "-z", base, "HEAD", cwd=self.root)
        out = {}
        for path in names.split("\0")[:-1]:
            if os.path.basename(path) == "sensitive.nix":
                out[path] = self.file_hosts(path)
                continue
            if path.endswith(".nix") or path == "flake.lock":
                old, new = (
                    run("git", "show", f"{rev}:{path}", cwd=self.root, check=False) for rev in (base, "HEAD")
                )
                if path == "flake.lock":
                    out[path] = self.lock_hosts(old, new)
                elif path == PKG_LIST:
                    out[path] = self.pkg_list_hosts(old, new)
                else:
                    out[path] = self.file_hosts(path, old + new)
            elif re.match(r"(nixos|modules|home-manager|overlays|lib|pkgs|secrets|hosts|system-manager|patches|phones|\.forgejo)/", path):
                out[path] = self.file_hosts(path)
            # Anything else (docs, main.tf, .agents) isn't part of a host.
        return {path: hosts | self.blind for path, hosts in out.items()}


def main():
    ap = argparse.ArgumentParser(description="Which hosts can a change affect?")
    ap.add_argument("--base", required=True, help="revision that was already checked")
    ap.add_argument("--skippable", help="write the unaffected hosts here, one per line")
    args = ap.parse_args()

    repo = Repo(run("git", "rev-parse", "--show-toplevel").strip())
    files = repo.affected(args.base)
    hit = set().union(*files.values()) if files else set()
    skip = sorted(repo.all - hit)
    for path, hosts in files.items():
        who = "every host" if hosts == repo.all else ", ".join(sorted(hosts)) or "no host"
        print(f"{path}: {who}")
    print(f"Affected ({len(hit)}/{len(repo.all)}): {' '.join(sorted(hit)) or 'none'}")
    print(f"Could be skipped ({len(skip)}): {' '.join(skip) or 'none'}")
    if args.skippable:
        with open(args.skippable, "w") as f:
            f.writelines(h + "\n" for h in skip)


if __name__ == "__main__":
    sys.exit(main())
