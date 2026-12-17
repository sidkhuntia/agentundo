#!/usr/bin/env python3
"""Experiment 4: bulk APFS clonefile / update / delete benchmark.

Measures what it costs to protect thousands of small, disposable files with
APFS copy-on-write clones, against an unprotected baseline:

  * update all N files, update 1% of them (clone-before-write vs plain write)
  * delete all N files (manifest + rename-to-trash, manifest + clone + unlink)
  * full snapshot (per-file clonefile, single directory clonefile, plain copy)
  * incremental snapshot after 1% of files changed (scan + clone changed only)

Everything happens inside one freshly created temp directory that this script
alone owns and removes. It never uses sudo, never touches git, and never
asks for approval; it needs only a writable APFS directory.

Run:    python3 experiments/load.py                       # 5000 x 4 KiB, 5 reps
        python3 experiments/load.py --files 20000 --reps 7 --json out.json
Repeat: the same --seed gives the same payloads, the same changed 1% and the
        same scenario order; only wall-clock timings vary between runs.
"""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import platform
import random
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

DIRS = 64
CLONE_NOFOLLOW = 0x0001
RENAME_EXCL = 0x00000004
MARKER = ".agentundo-load-owned"

libc = ctypes.CDLL(None, use_errno=True)
libc.clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
libc.clonefile.restype = ctypes.c_int
libc.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
libc.renamex_np.restype = ctypes.c_int


class Statfs(ctypes.Structure):
    _fields_ = [
        ("f_bsize", ctypes.c_uint32), ("f_iosize", ctypes.c_int32),
        ("f_blocks", ctypes.c_uint64), ("f_bfree", ctypes.c_uint64),
        ("f_bavail", ctypes.c_uint64), ("f_files", ctypes.c_uint64),
        ("f_ffree", ctypes.c_uint64), ("f_fsid", ctypes.c_int32 * 2),
        ("f_owner", ctypes.c_uint32), ("f_type", ctypes.c_uint32),
        ("f_flags", ctypes.c_uint32), ("f_fssubtype", ctypes.c_uint32),
        ("f_fstypename", ctypes.c_char * 16), ("f_mntonname", ctypes.c_char * 1024),
        ("f_mntfromname", ctypes.c_char * 1024), ("f_flags_ext", ctypes.c_uint32),
        ("f_reserved", ctypes.c_uint32 * 7),
    ]


def statfs(path: str) -> Statfs:
    s = Statfs()
    if libc.statfs(os.fsencode(path), ctypes.byref(s)) != 0:
        raise OSError(ctypes.get_errno(), "statfs failed", path)
    return s


def free_bytes(path: str) -> int:
    s = statfs(path)
    return s.f_bavail * s.f_bsize


def clone(src: bytes, dst: bytes) -> None:
    if libc.clonefile(src, dst, CLONE_NOFOLLOW) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), dst.decode(errors="replace"))


def rename_excl(src: bytes, dst: bytes) -> None:
    if libc.renamex_np(src, dst, RENAME_EXCL) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), dst.decode(errors="replace"))


def ms(t0: int) -> float:
    return (time.perf_counter_ns() - t0) / 1e6


def rel(i: int) -> str:
    return f"d{i % DIRS:02d}/f{i:06d}.dat"


class Ctx:
    """Per-scenario state: fresh dataset plus sibling dirs, all under one owned root."""

    def __init__(self, base: str, args, payloads, updated, changed):
        self.base, self.args = base, args
        self.n = args.files
        self.payloads, self.updated, self.changed = payloads, updated, changed
        self.data = os.path.join(base, "data")
        self.snap = os.path.join(base, "snap")
        self.snap2 = os.path.join(base, "snap2")
        self.trash = os.path.join(base, "trash")
        self.manifest = os.path.join(base, "manifest")
        for d in (self.data, self.snap, self.snap2, self.trash, self.manifest):
            os.makedirs(d)
        self.populate()

    def p(self, root: str, i: int) -> bytes:
        return os.fsencode(os.path.join(root, rel(i)))

    def populate(self) -> None:
        for d in range(DIRS):
            os.makedirs(os.path.join(self.data, f"d{d:02d}"))
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
        for i in range(self.n):
            fd = os.open(self.p(self.data, i), flags, 0o600)
            os.write(fd, self.payloads[i])
            os.close(fd)

    def mutate(self, idxs) -> None:
        flags = os.O_WRONLY | (os.O_TRUNC if self.args.update_mode == "truncate" else 0)
        for i in idxs:
            fd = os.open(self.p(self.data, i), flags)
            os.write(fd, self.updated[i])
            os.close(fd)

    def clone_into(self, root: str, idxs, made: set | None = None) -> None:
        made = set() if made is None else made
        for i in idxs:
            d = i % DIRS
            if d not in made:
                os.makedirs(os.path.join(root, f"d{d:02d}"), exist_ok=True)
                made.add(d)
            clone(self.p(self.data, i), self.p(root, i))

    def read(self, root: str, i: int) -> bytes:
        with open(self.p(root, i), "rb") as f:
            return f.read()


def walk_state(root: str) -> dict:
    """Scan every directory; return {relpath: (size, mtime_ns)}."""
    out = {}
    for d in sorted(os.listdir(root)):
        dp = os.path.join(root, d)
        with os.scandir(dp) as it:
            for e in it:
                st = e.stat(follow_symlinks=False)
                out[f"{d}/{e.name}"] = (st.st_size, st.st_mtime_ns)
    return out


def write_manifest(c: Ctx, i: int, key: str) -> None:
    rec = json.dumps({"path": os.path.join(c.data, rel(i)), "key": key,
                      "time": time.time()}).encode()
    fd = os.open(os.path.join(c.manifest, key + ".json"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, rec)
    os.close(fd)


def check(cond: bool, what: str) -> None:
    if not cond:
        raise AssertionError("verification failed: " + what)


# --- scenarios: each returns {"total_ms": float, "unit": int, ...extra phase metrics} ---

def s_base_update_all(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    c.mutate(range(c.n))
    total = ms(t)
    check(c.read(c.data, c.n // 2) == c.updated[c.n // 2], "update_all content")
    return {"total_ms": total, "unit": c.n}


def s_clone_update_all(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    c.clone_into(c.snap, range(c.n))
    protect = ms(t)
    t = time.perf_counter_ns()
    c.mutate(range(c.n))
    mutate = ms(t)
    for i in range(0, c.n, max(1, c.n // 500)):
        check(c.read(c.snap, i) == c.payloads[i], "clone holds pre-update bytes")
        check(c.read(c.data, i) == c.updated[i], "original holds new bytes")
    return {"total_ms": protect + mutate, "unit": c.n, "protect_ms": protect, "mutate_ms": mutate}


def s_base_update_pct(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    c.mutate(c.changed)
    total = ms(t)
    return {"total_ms": total, "unit": len(c.changed)}


def s_clone_update_pct(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    c.clone_into(c.snap, c.changed)
    protect = ms(t)
    t = time.perf_counter_ns()
    c.mutate(c.changed)
    mutate = ms(t)
    for i in c.changed:
        check(c.read(c.snap, i) == c.payloads[i], "clone holds pre-update bytes (1%)")
        check(c.read(c.data, i) == c.updated[i], "original holds new bytes (1%)")
    return {"total_ms": protect + mutate, "unit": len(c.changed), "protect_ms": protect, "mutate_ms": mutate}


def s_base_delete_all(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    for i in range(c.n):
        os.unlink(c.p(c.data, i))
    total = ms(t)
    check(not os.path.exists(c.p(c.data, 0)), "files deleted")
    return {"total_ms": total, "unit": c.n}


def s_rename_delete_all(c: Ctx) -> dict:
    keys = [uuid.uuid4().hex for _ in range(c.n)]
    t = time.perf_counter_ns()
    for i in range(c.n):
        write_manifest(c, i, keys[i])
        rename_excl(c.p(c.data, i), os.fsencode(os.path.join(c.trash, keys[i])))
    total = ms(t)
    for i in range(0, c.n, max(1, c.n // 500)):
        with open(os.path.join(c.trash, keys[i]), "rb") as f:
            check(f.read() == c.payloads[i], "trash holds bytes")
    check(len(os.listdir(c.manifest)) == c.n, "manifest count")
    return {"total_ms": total, "unit": c.n}


def s_clone_delete_all(c: Ctx) -> dict:
    keys = [uuid.uuid4().hex for _ in range(c.n)]
    t = time.perf_counter_ns()
    for i in range(c.n):
        write_manifest(c, i, keys[i])
        clone(c.p(c.data, i), os.fsencode(os.path.join(c.trash, keys[i])))
        os.unlink(c.p(c.data, i))
    total = ms(t)
    for i in range(0, c.n, max(1, c.n // 500)):
        with open(os.path.join(c.trash, keys[i]), "rb") as f:
            check(f.read() == c.payloads[i], "clone trash holds bytes")
    return {"total_ms": total, "unit": c.n}


def s_snapshot_files(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    c.clone_into(c.snap, range(c.n))
    total = ms(t)
    return {"total_ms": total, "unit": c.n}


def s_snapshot_dir(c: Ctx) -> dict:
    target = os.path.join(c.base, "dirclone")
    t = time.perf_counter_ns()
    clone(os.fsencode(c.data), os.fsencode(target))
    total = ms(t)
    for i in range(0, c.n, max(1, c.n // 500)):
        check(c.read(target, i) == c.payloads[i], "dir clone content")
    return {"total_ms": total, "unit": 1}


def s_copy_files(c: Ctx) -> dict:
    made: set = set()
    t = time.perf_counter_ns()
    for i in range(c.n):
        d = i % DIRS
        if d not in made:
            os.makedirs(os.path.join(c.snap, f"d{d:02d}"), exist_ok=True)
            made.add(d)
        shutil.copyfile(c.p(c.data, i), c.p(c.snap, i))
    total = ms(t)
    return {"total_ms": total, "unit": c.n}


def s_base_scan(c: Ctx) -> dict:
    t = time.perf_counter_ns()
    st = walk_state(c.data)
    total = ms(t)
    check(len(st) == c.n, "scan saw every file")
    return {"total_ms": total, "unit": c.n}


def s_incremental_pct(c: Ctx) -> dict:
    # Untimed setup: full snapshot S0 plus its recorded state, then 1% of files change.
    c.clone_into(c.snap, range(c.n))
    prev = walk_state(c.data)
    c.mutate(c.changed)
    t = time.perf_counter_ns()
    cur = walk_state(c.data)
    scan = ms(t)
    t = time.perf_counter_ns()
    dirty = sorted(int(k.split("/")[1][1:7]) for k, v in cur.items() if prev.get(k) != v)
    c.clone_into(c.snap2, dirty)
    protect = ms(t)
    check(dirty == sorted(c.changed), "incremental scan found exactly the changed files")
    for i in dirty:
        check(c.read(c.snap2, i) == c.updated[i], "incremental clone content")
    return {"total_ms": scan + protect, "unit": c.n, "scan_ms": scan, "clone_ms": protect,
            "changed": len(dirty)}


SCENARIOS = {
    "base_update_all": s_base_update_all,
    "clone_update_all": s_clone_update_all,
    "base_update_pct": s_base_update_pct,
    "clone_update_pct": s_clone_update_pct,
    "base_delete_all": s_base_delete_all,
    "rename_delete_all": s_rename_delete_all,
    "clone_delete_all": s_clone_delete_all,
    "snapshot_files": s_snapshot_files,
    "snapshot_dir": s_snapshot_dir,
    "copy_files": s_copy_files,
    "base_scan": s_base_scan,
    "incremental_pct": s_incremental_pct,
}
# scenario -> reference it is compared against
REFS = {
    "clone_update_all": "base_update_all", "clone_update_pct": "base_update_pct",
    "rename_delete_all": "base_delete_all", "clone_delete_all": "base_delete_all",
    "snapshot_files": "copy_files", "snapshot_dir": "snapshot_files",
    "incremental_pct": "snapshot_files",
}
LABELS = {
    "base_update_all": "update all, unprotected", "clone_update_all": "update all, clone first",
    "base_update_pct": "update 1%, unprotected", "clone_update_pct": "update 1%, clone first",
    "base_delete_all": "delete all, unprotected (unlink)",
    "rename_delete_all": "delete all, manifest + rename to trash",
    "clone_delete_all": "delete all, manifest + clone + unlink",
    "snapshot_files": "full snapshot, clonefile per file", "snapshot_dir": "full snapshot, one dir clonefile",
    "copy_files": "full snapshot, byte copy per file", "base_scan": "scan only (walk + stat)",
    "incremental_pct": "incremental snapshot, 1% changed",
}


def space_pass(root: str, args, payloads, updated, changed) -> dict:
    """Free-space delta for the snapshot flavours. Untimed and indicative only."""
    out = {}
    for name in ("snapshot_files", "snapshot_dir", "copy_files", "clone_update_all"):
        base = os.path.join(root, "space-" + name)
        os.makedirs(base)
        c = Ctx(base, args, payloads, updated, changed)
        os.sync()
        before = free_bytes(root)
        SCENARIOS[name](c)
        os.sync()
        out[name] = before - free_bytes(root)
        shutil.rmtree(base)
    return out


def environment(root: str, args) -> dict:
    s = statfs(root)
    sw = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    return {
        "macos": sw, "machine": platform.machine(), "cpus": os.cpu_count(),
        "python": platform.python_version(), "fstype": s.f_fstypename.decode(),
        "mount": s.f_mntonname.decode(), "free_gib": round(free_bytes(root) / 2**30, 1),
        "files": args.files, "bytes_per_file": args.size, "reps": args.reps, "seed": args.seed,
        "pct": args.pct, "update_mode": args.update_mode,
    }


def fmt_table(rows) -> str:
    w = [max(len(str(r[i])) for r in rows) for i in range(len(rows[0]))]
    lines = []
    for k, r in enumerate(rows):
        lines.append("  ".join(str(v).ljust(w[0]) if i == 0 else str(v).rjust(w[i]) for i, v in enumerate(r)))
        if k == 0:
            lines.append("  ".join("-" * x for x in w))
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--files", type=int, default=5000, help="number of small files (default 5000)")
    ap.add_argument("--size", type=int, default=4096, help="bytes per file (default 4096)")
    ap.add_argument("--reps", type=int, default=5, help="repetitions per scenario (default 5)")
    ap.add_argument("--pct", type=float, default=1.0, help="percent of files changed (default 1)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--update-mode", choices=["truncate", "inplace"], default="truncate",
                    help="truncate = open(O_TRUNC) like most editors; inplace = overwrite same extent")
    ap.add_argument("--root", default=tempfile.gettempdir(), help="parent dir for the disposable workspace")
    ap.add_argument("--json", help="write raw results to this file")
    ap.add_argument("--keep", action="store_true", help="do not delete the workspace afterwards")
    args = ap.parse_args()

    if sys.platform != "darwin":
        print("load.py needs macOS/APFS (clonefile)", file=sys.stderr)
        return 2
    if args.files < 100 or args.size < 1 or args.reps < 1 or not 0 < args.pct <= 100:
        print("need --files >= 100, --size >= 1, --reps >= 1, 0 < --pct <= 100", file=sys.stderr)
        return 2

    parent = os.path.realpath(args.root)
    os.makedirs(parent, exist_ok=True)
    if statfs(parent).f_fstypename != b"apfs":
        print(f"{parent} is not on APFS; clonefile results would be meaningless", file=sys.stderr)
        return 2
    need = args.files * args.size * 8
    if free_bytes(parent) < need + (2 << 30):
        print("not enough free space for this run", file=sys.stderr)
        return 2

    root = tempfile.mkdtemp(prefix="agentundo-load-", dir=parent)
    open(os.path.join(root, MARKER), "w").close()

    rng = random.Random(args.seed)
    payloads = [rng.randbytes(args.size) for _ in range(args.files)]
    updated = [rng.randbytes(args.size) for _ in range(args.files)]
    k = max(1, round(args.files * args.pct / 100))
    changed = sorted(rng.sample(range(args.files), k))

    try:
        probe_dir = os.path.join(root, "probe")
        os.makedirs(probe_dir)
        with open(os.path.join(probe_dir, "a"), "wb") as f:
            f.write(b"x")
        clone(os.fsencode(os.path.join(probe_dir, "a")), os.fsencode(os.path.join(probe_dir, "b")))
        shutil.rmtree(probe_dir)

        env = environment(parent, args)
        print(f"workspace {root}  ({env['fstype']} on {env['mount']}, {env['free_gib']} GiB free)")
        print(f"{args.files} files x {args.size} B, {k} changed ({args.pct}%), {args.reps} reps, seed {args.seed}, "
              f"update mode {args.update_mode}\n")

        results = {n: [] for n in SCENARIOS}
        for rep in range(args.reps):
            order = list(SCENARIOS)
            random.Random(args.seed * 1000 + rep).shuffle(order)
            for name in order:
                base = os.path.join(root, f"{rep}-{name}")
                os.makedirs(base)
                c = Ctx(base, args, payloads, updated, changed)
                results[name].append(SCENARIOS[name](c))
                shutil.rmtree(base)
            print(f"rep {rep + 1}/{args.reps} done", flush=True)

        space = space_pass(root, args, payloads, updated, changed)

        med = {n: statistics.median(r["total_ms"] for r in rs) for n, rs in results.items()}
        rows = [("scenario", "median ms", "min", "max", "us/file", "vs reference")]
        for n, rs in results.items():
            t = [r["total_ms"] for r in rs]
            unit = rs[0]["unit"]
            ref = REFS.get(n)
            vs = ""
            if ref:
                vs = f"{med[n] / med[ref]:.2f}x {ref} ({med[n] - med[ref]:+.1f} ms)"
            rows.append((LABELS[n], f"{med[n]:.1f}", f"{min(t):.1f}", f"{max(t):.1f}",
                         f"{med[n] * 1000 / unit:.1f}", vs))
        print("\n" + fmt_table(rows))

        def part(n, key):
            return statistics.median(r[key] for r in results[n])
        print("\nphase split (median ms):")
        print(f"  clone update all : clone {part('clone_update_all', 'protect_ms'):.1f} + write {part('clone_update_all', 'mutate_ms'):.1f}"
              f"   (baseline write {med['base_update_all']:.1f})")
        print(f"  clone update 1%  : clone {part('clone_update_pct', 'protect_ms'):.1f} + write {part('clone_update_pct', 'mutate_ms'):.1f}"
              f"   (baseline write {med['base_update_pct']:.1f})")
        print(f"  incremental 1%   : scan {part('incremental_pct', 'scan_ms'):.1f} + clone {part('incremental_pct', 'clone_ms'):.1f} "
              f"({results['incremental_pct'][0]['changed']} files)")

        logical = args.files * args.size / 2**20
        print(f"\nfree-space delta, logical dataset {logical:.1f} MiB (indicative, one pass, os.sync before/after):")
        for n, b in space.items():
            print(f"  {LABELS[n]:<42} {b / 2**20:8.1f} MiB")

        print("""
verification: every run checked clone bytes == pre-change bytes, current bytes == new bytes,
trash bytes == deleted bytes, and that the incremental scan found exactly the changed files.

limitations:
  - Measures raw filesystem calls only. It does not include the agentundo rm shim's process
    spawn, the FSEvents watcher, session bookkeeping, or restore time.
  - Page cache is warm and unpurged (purge needs sudo, which this experiment never uses);
    no fsync, so timings exclude durable-to-disk latency. Results are not cold-cache numbers.
  - Small files only (default 4 KiB). Each clone still costs one metadata operation, so
    per-file cost is flat in size; large files would copy-on-write more blocks when rewritten.
  - Clones need the same APFS volume as the source; cross-volume protection falls back to copy.
  - Free-space deltas come from statfs on a shared container with background activity and
    lazy allocation: treat them as order-of-magnitude, not exact.
  - Timings vary with machine load, Spotlight/FSEvents, thermal state and APFS snapshots.
    Compare medians from the same machine and run; the seed fixes data and order, not timing.
  - Single-threaded; parallel clone/rename would change the numbers.""")

        if args.json:
            with open(args.json, "w") as f:
                json.dump({"environment": env, "changed": k, "results": results, "median_ms": med,
                           "space_bytes": space}, f, indent=2)
            print(f"\nraw results: {args.json}")
    finally:
        real = os.path.realpath(root)
        if args.keep:
            print(f"\nkept workspace: {real}")
        elif real.startswith(parent + os.sep) and os.path.exists(os.path.join(real, MARKER)):
            shutil.rmtree(real)
    return 0


if __name__ == "__main__":
    sys.exit(main())
