"""Import third-party IP blocklists into CrowdSec as expiring ban decisions.

Lists (chosen 2026-12-25; both free to use for our own servers):
  - IPsum level 3: IPs that appear on at least 3 of ~30 public blocklists
    (https://github.com/stamparm/ipsum, The Unlicense). Mostly scanners and
    brute-forcers. Lower levels catch more but with more false positives.
  - Spamhaus DROP: networks run by criminals or hijacked outright
    (https://www.spamhaus.org/drop/). Their terms ask for at most one fetch an
    hour; we fetch once a day.

Each run downloads and parses everything first, and only then swaps the
previous import out for the new one, so a failed download leaves yesterday's
decisions in place instead of none. Decisions last 25h: if this job stops
running, the lists expire on their own within a day instead of going stale.

Every entry overlapping the allowlist (local, tailnet, home and our own
addresses; see allowlist.nix) is dropped before import, so a third-party list
can never block us.

Usage: blocklists.py <allowlist.json>
"""

import ipaddress
import json
import subprocess
import sys
import tempfile
import urllib.request

DURATION = "25h"
SOURCES = {
    # reason (also used to find this source's previous import) -> (url, kind)
    "ipsum-level3": ("https://raw.githubusercontent.com/stamparm/ipsum/master/levels/3.txt", "lines"),
    "spamhaus-drop-v4": ("https://www.spamhaus.org/drop/drop_v4.json", "ndjson"),
    "spamhaus-drop-v6": ("https://www.spamhaus.org/drop/drop_v6.json", "ndjson"),
}


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "crowdsec-blocklist-import"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read().decode()


def parse(text, kind):
    nets = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if kind == "ndjson":
            entry = json.loads(line)
            if "cidr" not in entry:  # trailing metadata record
                continue
            line = entry["cidr"]
        nets.append(ipaddress.ip_network(line.split()[0], strict=False))
    return nets


def main():
    allow = [ipaddress.ip_network(c) for c in json.load(open(sys.argv[1]))]

    parsed = {}
    for reason, (url, kind) in SOURCES.items():
        nets = parse(fetch(url), kind)
        # A list that parses to (almost) nothing means the source changed
        # format or served an error page: refuse rather than wipe the import.
        if len(nets) < 50:
            sys.exit(f"{reason}: only {len(nets)} entries parsed from {url}, refusing to import")
        kept = [n for n in nets if not any(n.version == a.version and n.overlaps(a) for a in allow)]
        print(f"{reason}: {len(nets)} entries, {len(nets) - len(kept)} dropped by the allowlist")
        parsed[reason] = kept

    for reason, nets in parsed.items():
        singles = [str(n.network_address) for n in nets if n.num_addresses == 1]
        ranges = [str(n) for n in nets if n.num_addresses > 1]
        subprocess.run(["cscli", "decisions", "delete", "--scenario", reason], check=False,
                       stdout=subprocess.DEVNULL)
        for scope, values in (("ip", singles), ("range", ranges)):
            if not values:
                continue
            with tempfile.NamedTemporaryFile("w", suffix=".txt") as f:
                f.write("\n".join(values) + "\n")
                f.flush()
                subprocess.run(["cscli", "decisions", "import", "--input", f.name,
                                "--format", "values", "--scope", scope, "--type", "ban",
                                "--duration", DURATION, "--reason", reason], check=True)


if __name__ == "__main__":
    main()
