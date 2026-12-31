#!/usr/bin/env python3
"""Has a newer push made this check-hosts run pointless?

Usage: superseded.py <sha> <main-ref>

Checks run one at a time (see check.yml), so pushes in quick succession queue
up. When this run finally starts and main already has a later commit that gets
a run of its own, that run checks everything this one would. Writes
superseded=true|false to $GITHUB_OUTPUT. Any doubt means false: check.

A later commit counts only if it starts a run: it touches a path check.yml
watches, isn't the flake bot's (pushes made with the Actions token trigger
nothing) and doesn't say [skip ci].
"""

import os
from pathlib import Path
import re
import subprocess
import sys

BOT = "actions@git.bcnelson.dev"
SKIP_CI = re.compile(r"\[(skip ci|ci skip|no ci|skip actions|actions skip)\]", re.I)
WORKFLOW = Path(__file__).resolve().parents[1] / "workflows/check.yml"


def push_paths(text):
    """The on.push.paths globs of a workflow."""
    block = text.split("\n  push:\n", 1)[1]
    block = re.split(r"\n {0,2}[\w]", block.split("    paths:\n", 1)[1], maxsplit=1)[0]
    return re.findall(r'^ +- "([^"]+)"', block, re.M)


def glob_re(glob):
    out = re.escape(glob).replace(r"\*\*/", "(?:.*/)?").replace(r"\*\*", ".*").replace(r"\*", "[^/]*")
    return re.compile(out + r"\Z")


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def superseded_by(sha, main, globs):
    """The newest later commit with a run of its own, or None."""
    if subprocess.run(["git", "merge-base", "--is-ancestor", sha, main], capture_output=True).returncode:
        return None
    watched = [glob_re(g) for g in globs]
    for commit in git("rev-list", f"{sha}..{main}").split():
        author, _, message = git("show", "-s", "--format=%ae%n%B", commit).partition("\n")
        if author == BOT or SKIP_CI.search(message):
            continue
        files = git("diff-tree", "--no-commit-id", "--name-only", "-r", "-m", commit).splitlines()
        if any(w.match(f) for w in watched for f in files):
            return commit
    return None


def main():
    sha, ref = sys.argv[1:3]
    try:
        by = superseded_by(sha, ref, push_paths(WORKFLOW.read_text()))
    except (subprocess.CalledProcessError, IndexError, OSError) as e:
        print(f"Can't tell whether a newer commit replaces this one, so checking it: {e}")
        by = None
    if by:
        print(f"Superseded by {by[:10]}, which has its own run: skipping this check and its deploy.")
    with open(os.environ.get("GITHUB_OUTPUT", os.devnull), "a") as f:
        f.write(f"superseded={'true' if by else 'false'}\n")


if __name__ == "__main__":
    main()
