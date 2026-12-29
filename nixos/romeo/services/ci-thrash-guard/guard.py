"""Pause CI jobs while the CI memory budget thrashes, and resume them after.

romeo's Forgejo runner puts every job in its own rootless Podman container,
each one a cgroup (libpod-<64 hex>.scope) under user-<uid>.slice, which holds
the CI memory budget (MemoryHigh/MemoryMax). When the jobs together need more
than that, the kernel evicts their page cache and re-reads it on every fault:
2 GB/s of reads, 80% iowait, load ~175 and almost no progress (2026-12-29).

This loop watches that slice's memory pressure. When it stays high, it
freezes (cgroup.freeze) the job container using the most memory: on
2026-12-29 one nix build held 21 of the 30 GB next to two cargo tests. While
it is frozen its page cache can still be reclaimed, so the others get room
to finish. One at a time, never the last running job. When pressure stays low, it thaws
the job it froze first. A frozen job keeps its memory, but stops allocating
and stops refaulting, which is what the thrash is made of. Freezing is
invisible to the job (the runner process is not frozen and keeps reporting to
Forgejo), apart from the wall-clock time a job's timeout-minutes counts.
"""

import argparse
import glob
import os
import re
import sys
import time

JOB_SCOPE = re.compile(r"^libpod-[0-9a-f]{64}\.scope$")


def log(msg):
    print(msg, flush=True)


def full_avg10(slice_dir):
    """`full avg10` of the slice's memory.pressure, in percent."""
    with open(os.path.join(slice_dir, "memory.pressure")) as f:
        for line in f:
            if line.startswith("full "):
                fields = dict(kv.split("=") for kv in line.split()[1:])
                return float(fields["avg10"])
    return 0.0


def job_scopes(slice_dir):
    """Job containers' cgroup dirs (not conmon, pause or netns scopes)."""
    out = []
    for path in glob.glob(os.path.join(slice_dir, "**", "libpod-*.scope"), recursive=True):
        if JOB_SCOPE.match(os.path.basename(path)):
            out.append(path)
    return out


def procs(cg):
    """Every process in cg and below: crun puts them in a `container` child."""
    out = []
    for path in glob.glob(os.path.join(cg, "**", "cgroup.procs"), recursive=True):
        try:
            with open(path) as f:
                out.extend(int(p) for p in f.read().split())
        except OSError:
            pass
    return out


def memory(cg):
    try:
        with open(os.path.join(cg, "memory.current")) as f:
            return int(f.read())
    except (OSError, ValueError):
        return 0


def started(cg):
    """Start time (clock ticks since boot) of the oldest process in cg."""
    best = None
    for pid in procs(cg):
        try:
            with open(f"/proc/{pid}/stat") as f:
                stat = f.read()
            t = int(stat.rsplit(")", 1)[1].split()[19])
        except (OSError, IndexError, ValueError):
            continue
        best = t if best is None else min(best, t)
    return best


def describe(cg):
    """Container id plus the busiest-looking command, for the log."""
    cid = os.path.basename(cg)[len("libpod-"):][:12]
    cmd = ""
    for pid in procs(cg)[:200]:
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                c = f.read().replace(b"\0", b" ").decode(errors="replace").strip()
        except OSError:
            continue
        if c and not c.startswith(("tail -f", "/bin/sh", "sh ", "bash ")):
            cmd = c[:120]
            break
    return f"{cid} ({cmd})" if cmd else cid


def frozen(cg):
    try:
        with open(os.path.join(cg, "cgroup.freeze")) as f:
            return f.read().strip() == "1"
    except OSError:
        return False


def set_freeze(cg, on, dry_run):
    if dry_run:
        return True
    try:
        with open(os.path.join(cg, "cgroup.freeze"), "w") as f:
            f.write("1" if on else "0")
        return True
    except OSError as e:
        log(f"could not {'freeze' if on else 'thaw'} {cg}: {e}")
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--slice", required=True, help="cgroup dir of the CI slice")
    ap.add_argument("--pause-at", type=float, default=10.0, help="full avg10 %% that counts as thrashing")
    ap.add_argument("--resume-below", type=float, default=2.0, help="full avg10 %% that counts as calm")
    ap.add_argument("--pause-after", type=int, default=30, help="seconds of thrashing before a pause")
    ap.add_argument("--resume-after", type=int, default=60, help="seconds of calm before a resume")
    ap.add_argument("--cooldown", type=int, default=120, help="seconds between two actions")
    ap.add_argument("--interval", type=int, default=10)
    ap.add_argument("--min-job-mb", type=int, default=512, help="smaller containers are not counted as jobs")
    ap.add_argument("--dry-run", action="store_true", help="log decisions, freeze nothing")
    ap.add_argument("--once", action="store_true", help="print the state and exit")
    ap.add_argument("--thaw-all", action="store_true", help="thaw every frozen job and exit")
    a = ap.parse_args()
    a.min_job_bytes = a.min_job_mb * 1024 * 1024

    if a.thaw_all or a.once:
        p = full_avg10(a.slice)
        for cg in job_scopes(a.slice):
            if a.once:
                log(f"{'frozen' if frozen(cg) else 'running'}  {memory(cg) >> 20} MB  {describe(cg)}")
            elif frozen(cg) and set_freeze(cg, False, a.dry_run):
                log(f"thawed {describe(cg)}")
        if a.once:
            log(f"memory full avg10 = {p}%")
        return 0

    # Jobs this guard froze, oldest first. A job someone else froze is left alone.
    paused = []
    hot_since = calm_since = None
    last_action = 0.0
    log(f"watching {a.slice}: pause above {a.pause_at}% for {a.pause_after}s, "
        f"resume below {a.resume_below}% for {a.resume_after}s{' (dry run)' if a.dry_run else ''}")

    while True:
        now = time.monotonic()
        try:
            p = full_avg10(a.slice)
        except OSError as e:
            log(f"cannot read pressure: {e}")
            time.sleep(a.interval)
            continue

        scopes = job_scopes(a.slice)
        live = set(scopes)
        for cg in [c for c in paused if c not in live]:
            log(f"paused job {os.path.basename(cg)[7:19]} is gone (finished or cancelled)")
            paused.remove(cg)
        # A job's service containers (a test Postgres, say) are scopes too;
        # only containers holding real memory count as work, so a job's own
        # Postgres never counts as "another job still running".
        running = [c for c in scopes if not frozen(c) and memory(c) >= a.min_job_bytes]

        hot_since = (hot_since or now) if p >= a.pause_at else None
        calm_since = (calm_since or now) if p < a.resume_below else None
        cooled = now - last_action >= a.cooldown

        if paused and not running:
            # Nothing else is going: a paused job only waits for itself.
            cg = paused.pop(0)
            if set_freeze(cg, False, a.dry_run):
                log(f"resumed {describe(cg)}: no other job is running")
                last_action = now
        elif hot_since and now - hot_since >= a.pause_after and cooled and len(running) >= 2:
            # The biggest job: it allocates and refaults the most, and while it
            # is frozen the kernel can still reclaim its page cache, which is
            # the room the others need to finish. Ties go to the newest, which
            # has done the least work.
            pick = max(running, key=lambda c: (memory(c), started(c) or 0))
            if set_freeze(pick, True, a.dry_run):
                log(f"paused {describe(pick)} ({memory(pick) >> 20} MB): memory full avg10 {p}% for "
                    f"{int(now - hot_since)}s, {len(running) - 1} job(s) still running")
                if not a.dry_run:
                    paused.append(pick)
                last_action = now
                hot_since = None
        elif paused and calm_since and now - calm_since >= a.resume_after and cooled:
            cg = paused.pop(0)
            if set_freeze(cg, False, a.dry_run):
                log(f"resumed {describe(cg)}: memory full avg10 {p}% for {int(now - calm_since)}s")
                last_action = now
                calm_since = None

        time.sleep(a.interval)


if __name__ == "__main__":
    sys.exit(main())
