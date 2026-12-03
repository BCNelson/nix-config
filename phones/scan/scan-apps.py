#!/usr/bin/env nix
#! nix shell nixpkgs#python3 nixpkgs#apksigner nixpkgs#aapt nixpkgs#android-tools --command python3 -I
"""Scan a phone's installed apps into phones/apps.json (read-only on the phone).

For each package: `pm path` + `adb pull` of its base.apk, then apksigner (signing
certificates, verified) and aapt2 (label, version) locally. The APK is deleted right after.
Only what the oscar-os configuration needs is kept:

  { "<package>": { "label", "versionName", "signerCertSha256": [...], "signingCertificates": [...] } }

`signingCertificates` (base64 DER) is what a Play `unarchive` install hands Android: the
archived record must carry the certificates the Play-delivered APK is signed with.
Apps with key rotation (v3 lineage) list every certificate apksigner prints.

Usage:
  phones/scan/scan-apps.py --serial <adb serial> [--user-apps] [--refresh] [package ...]

  --user-apps   every third-party package of user 0 (`pm list packages -3`)
  --refresh     rescan packages already in apps.json
Packages already present are skipped, so an interrupted scan resumes where it stopped.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "apps.json")
CERT_RE = re.compile(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", re.S)


def adb(serial, *args, check=True):
    return subprocess.run(["adb", "-s", serial, *args], stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, check=check).stdout


def scan(serial, pkg, work):
    paths = [l[len("package:"):].strip() for l in adb(serial, "shell", "pm", "path", pkg).splitlines()
             if l.startswith("package:")]
    base = next((p for p in paths if p.endswith("/base.apk")), None)
    if base is None:
        raise RuntimeError("no base.apk (not installed for user 0?)")
    apk = os.path.join(work, "base.apk")
    adb(serial, "pull", base, apk)
    try:
        pem = subprocess.run(["apksigner", "verify", "--print-certs-pem", apk],
                             capture_output=True, text=True, check=True).stdout
        badging = subprocess.run(["aapt2", "dump", "badging", apk],
                                 capture_output=True, text=True, errors="replace").stdout
    finally:
        os.unlink(apk)
    certs = sorted({"".join(b.split()) for b in CERT_RE.findall(pem)})
    if not certs:
        raise RuntimeError("apksigner printed no certificates")
    label = (re.search(r"^application-label:'(.*)'$", badging, re.M)
             or re.search(r"^application-label-en(?:-US)?:'(.*)'$", badging, re.M)
             or re.search(r"^launchable-activity: .*label='([^']+)'", badging, re.M))
    vn = re.search(r"^package: .*versionName='([^']*)'", badging, re.M)
    return {
        "label": label.group(1) if label else None,
        "versionName": vn.group(1) if vn else None,
        "signerCertSha256": sorted(hashlib.sha256(base64.b64decode(c)).hexdigest() for c in certs),
        "signingCertificates": certs,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--serial", required=True)
    ap.add_argument("--user-apps", action="store_true")
    ap.add_argument("--refresh", action="store_true")
    ap.add_argument("packages", nargs="*")
    a = ap.parse_args()

    pkgs = list(a.packages)
    if a.user_apps:
        pkgs += [l[len("package:"):].strip() for l in
                 adb(a.serial, "shell", "pm", "list", "packages", "-3", "--user", "0").splitlines()
                 if l.startswith("package:")]
    data = json.load(open(OUT)) if os.path.exists(OUT) else {}
    failed = {}
    with tempfile.TemporaryDirectory() as work:
        for pkg in sorted(set(pkgs)):
            if pkg in data and not a.refresh:
                continue
            try:
                data[pkg] = scan(a.serial, pkg, work)
                print(f"ok   {pkg}", flush=True)
            except Exception as e:  # keep going; report at the end
                failed[pkg] = str(e).strip().splitlines()[-1] if str(e).strip() else type(e).__name__
                print(f"FAIL {pkg}: {failed[pkg]}", flush=True)
            # write after every app so an interrupted scan keeps its progress
            with open(OUT + ".tmp", "w") as f:
                json.dump(data, f, indent=2, sort_keys=True)
                f.write("\n")
            os.replace(OUT + ".tmp", OUT)
    print(f"{len(data)} apps in {os.path.relpath(OUT)}; {len(failed)} failed")
    for p, e in sorted(failed.items()):
        print(f"  {p}: {e}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
