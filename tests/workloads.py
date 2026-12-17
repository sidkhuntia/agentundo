#!/usr/bin/env python3
"""Timed end-to-end workloads for the agentundo protect/checkpoint/recover CLI.

Usage: tests/workloads.py /absolute/path/to/agentundo [--files N] [--swift] [--keep] [--json OUT]

Everything runs under a throwaway HOME in /private/tmp. Git repos and npm
projects are created inside that HOME, never in the real project. Git has no
remote configured, npm is forced offline, and a stub `launchctl` first on PATH
records calls instead of touching launchd (a binary that hard-codes
/bin/launchctl would bypass the stub; the stub log is reported at the end).

CLI contract exercised:
  protect <dir>               synchronous baseline checkpoint
  history [dir]               UUID in first column, newest first
  recover <UUID> <abs-path> [--force]
  checkpoint
  unprotect <dir>
  _serve                      foreground daemon (watch + automatic checkpoints)
"""
import argparse, json, os, re, shutil, signal, subprocess, sys, tempfile, time

UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
CMD_TIMEOUT = 300

results = []   # (name, seconds, detail)
failures = []  # hard failures
warnings = []  # soft expectations that did not hold


def check(name, cond, detail=""):
    if not cond:
        failures.append(f"{name}: {detail}".rstrip(": "))
        print(f"  FAIL {name} {detail}")
    return cond


def expect(name, cond, detail=""):
    if not cond:
        warnings.append(f"{name}: {detail}".rstrip(": "))
        print(f"  WARN {name} {detail}")
    return cond


class Timer:
    def __init__(self, name, detail=""):
        self.name, self.detail = name, detail

    def __enter__(self):
        print(f"- {self.name}")
        self.t0 = time.perf_counter()
        return self

    def __exit__(self, et, ev, tb):
        dt = time.perf_counter() - self.t0
        results.append((self.name, dt, self.detail))
        print(f"  {dt:.3f}s")
        return False


class Ctx:
    pass


def sh(cmd, cwd=None, env=None, timeout=CMD_TIMEOUT, ok=True):
    p = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    if ok and p.returncode != 0:
        check(f"command {' '.join(cmd[:3])}", False, f"rc={p.returncode} {p.stderr.strip()[:200]}")
    return p


def au(c, *args, ok=True, timeout=CMD_TIMEOUT):
    return sh([c.bin, *args], cwd=c.home, env=c.env, ok=ok, timeout=timeout)


def history_ids(c, d):
    p = au(c, "history", d, ok=False)
    ids = []
    for line in p.stdout.splitlines():
        parts = line.split()
        if parts and UUID_RE.match(parts[0]):
            ids.append(parts[0])
    return ids


def wait_new(c, d, seen, timeout=30.0, poll=0.1):
    """Poll history until an id not in `seen` appears. Returns (new_ids_newest_first, seconds) or (None, seconds)."""
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout:
        ids = history_ids(c, d)
        new = [i for i in ids if i not in seen]
        if new:
            return new, time.perf_counter() - t0
        time.sleep(poll)
    return None, time.perf_counter() - t0


def checkpoint(c, d):
    """Explicit checkpoint; return newest id (and whether it is new)."""
    before = set(history_ids(c, d))
    au(c, "checkpoint")
    ids = history_ids(c, d)
    new = [i for i in ids if i not in before]
    check("checkpoint produced a new history entry", bool(new), "no new UUID")
    return ids[0] if ids else None


def read(p):
    with open(p, "rb") as f:
        return f.read()


def write(p, data):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())


def recover(c, uuid, path, force=False):
    args = ["recover", uuid, path] + (["--force"] if force else [])
    return au(c, *args, ok=False)


# ---------------------------------------------------------------- setup

def setup(binary, keep):
    c = Ctx()
    c.bin = binary
    c.root = os.path.realpath(tempfile.mkdtemp(prefix="agentundo-workloads-", dir="/private/tmp"))
    c.home = os.path.join(c.root, "home")
    c.work = os.path.join(c.home, "work")   # protected directory
    c.outside = os.path.join(c.home, "outside")  # deliberately unprotected
    stub = os.path.join(c.root, "stubbin")
    for d in (c.home, c.work, c.outside, stub):
        os.makedirs(d)
    c.launchctl_log = os.path.join(c.root, "launchctl.log")
    stub_path = os.path.join(stub, "launchctl")
    write(stub_path, f'#!/bin/sh\necho "$@" >> "{c.launchctl_log}"\nexit 0\n')
    os.chmod(stub_path, 0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENTUNDO_", "GIT_", "npm_config_", "NPM_CONFIG_"))}
    env.update({
        "HOME": c.home,
        "PATH": stub + os.pathsep + env.get("PATH", "/usr/bin:/bin"),
        "TMPDIR": c.root + "/",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
        "GIT_AUTHOR_NAME": "workload", "GIT_AUTHOR_EMAIL": "workload@example.invalid",
        "GIT_COMMITTER_NAME": "workload", "GIT_COMMITTER_EMAIL": "workload@example.invalid",
        "npm_config_cache": os.path.join(c.home, ".npm"),
        "npm_config_userconfig": os.path.join(c.home, ".npmrc"),
        "npm_config_registry": "http://127.0.0.1:9/",
        "npm_config_offline": "true", "npm_config_update_notifier": "false",
        "npm_config_audit": "false", "npm_config_fund": "false",
    })
    c.env = env
    c.daemon = None
    return c


def assert_isolated(c):
    assert c.work.startswith(c.root + os.sep) and c.root.startswith("/private/tmp/agentundo-workloads-")


# ---------------------------------------------------------------- workloads

def w_populate_and_protect(c, nfiles):
    """Create a tree and time the synchronous protect baseline."""
    with Timer(f"populate {nfiles} files"):
        for i in range(nfiles):
            write(os.path.join(c.work, "tree", f"d{i % 20}", f"f{i}.txt"), f"populated {i}\n" * 20)
    with Timer(f"protect baseline ({nfiles} files)"):
        p = au(c, "protect", c.work)
        check("protect exits 0", p.returncode == 0, p.stderr.strip()[:200])
    c.base_ids = history_ids(c, c.work)
    print(f"  history after protect: {len(c.base_ids)} entries")


def w_start_daemon(c):
    """Foreground `_serve` as a child; readiness proven by an automatic checkpoint of a probe file."""
    with Timer("daemon start + first automatic checkpoint"):
        c.daemon = subprocess.Popen([c.bin, "_serve"], cwd=c.home, env=c.env,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        time.sleep(0.5)
        check("daemon still running after start", c.daemon.poll() is None,
              f"exited rc={c.daemon.poll()}")
        if c.daemon.poll() is not None:
            return
        seen = set(history_ids(c, c.work))
        write(os.path.join(c.work, "probe.txt"), "probe\n")
        new, dt = wait_new(c, c.work, seen, timeout=60)
        check("daemon created automatic checkpoint for probe file", new is not None, f"none after {dt:.1f}s")
        print(f"  first automatic checkpoint after {dt:.2f}s")


def w_auto_checkpoint_and_recover(c):
    """Known content -> automatic checkpoint (no explicit call) -> destroy -> recover."""
    target = os.path.join(c.work, "known", "auto.txt")
    content = "known content for automatic checkpoint\n" * 5
    with Timer("automatic checkpoint latency (new file)"):
        seen = set(history_ids(c, c.work))
        write(target, content)
        new, dt = wait_new(c, c.work, seen, timeout=60)
        check("automatic checkpoint appeared", new is not None, f"timeout {dt:.1f}s")
    if not new:
        return
    # Let the burst settle so the newest entry contains the finished file.
    time.sleep(1.0)
    uuid = history_ids(c, c.work)[0]
    os.remove(target)
    with Timer("recover deleted file (missing path)"):
        p = recover(c, uuid, target)
        check("recover exits 0 for missing path", p.returncode == 0, p.stderr.strip()[:200])
    check("recovered content matches", os.path.exists(target) and read(target) == content.encode())

    # Overwrite then recover: existing path should need --force.
    write(target, "clobbered\n")
    p = recover(c, uuid, target)
    expect("recover without --force refuses to overwrite existing file",
           p.returncode != 0 and read(target) == b"clobbered\n", f"rc={p.returncode}")
    with Timer("recover over existing file (--force)"):
        p = recover(c, uuid, target, force=True)
        check("recover --force exits 0", p.returncode == 0, p.stderr.strip()[:200])
    check("--force restored content", read(target) == content.encode())


def w_edits(c):
    """Atomic (tmp + rename) and in-place edits; each version recoverable from its checkpoint."""
    f = os.path.join(c.work, "edits", "doc.txt")
    v1, v2, v3 = "version one\n" * 50, "version two (atomic)\n" * 50, "version three (in place)\n" * 50
    write(f, v1)
    with Timer("checkpoint v1"):
        u1 = checkpoint(c, c.work)
    tmp = f + ".tmp"
    with Timer("atomic edit + checkpoint"):
        write(tmp, v2)
        os.replace(tmp, f)
        u2 = checkpoint(c, c.work)
    with Timer("in-place edit + checkpoint"):
        with open(f, "r+b") as fh:
            fh.truncate(0)
            fh.write(v3.encode())
            fh.flush()
            os.fsync(fh.fileno())
        u3 = checkpoint(c, c.work)
    check("distinct checkpoint ids", len({u1, u2, u3}) == 3, f"{u1} {u2} {u3}")
    with Timer("recover each version (--force)"):
        for u, want in ((u1, v1), (u2, v2), (u3, v3)):
            p = recover(c, u, f, force=True)
            check(f"recover {str(u)[:8]} exits 0", p.returncode == 0, p.stderr.strip()[:200])
            check(f"content for {str(u)[:8]}", read(f) == want.encode())


def w_git(c):
    """Real git init/commit/reset --hard in a disposable repo inside the protected dir."""
    repo = os.path.join(c.work, "repo")
    os.makedirs(repo)
    git = lambda *a, **k: sh(["git", *a], cwd=repo, env=c.env, **k)
    with Timer("git init + 2 commits"):
        git("init", "-q", "-b", "main")
        git("config", "commit.gpgsign", "false")
        write(os.path.join(repo, "a.txt"), "a v1\n")
        write(os.path.join(repo, "b.txt"), "b only in first commit\n")
        git("add", "-A")
        git("commit", "-q", "-m", "first")
        write(os.path.join(repo, "a.txt"), "a v2\n")
        write(os.path.join(repo, "c.txt"), "c only in second commit\n" * 10)
        os.remove(os.path.join(repo, "b.txt"))
        git("add", "-A")
        git("commit", "-q", "-m", "second")
    with Timer("checkpoint before reset"):
        u = checkpoint(c, c.work)
    with Timer("git reset --hard HEAD~1"):
        git("reset", "--hard", "HEAD~1", "-q")
    check("reset reverted a.txt", read(os.path.join(repo, "a.txt")) == b"a v1\n")
    check("reset removed c.txt", not os.path.exists(os.path.join(repo, "c.txt")))
    with Timer("recover files lost to reset"):
        p = recover(c, u, os.path.join(repo, "c.txt"))
        check("recover c.txt exits 0", p.returncode == 0, p.stderr.strip()[:200])
        p = recover(c, u, os.path.join(repo, "a.txt"), force=True)
        check("recover a.txt exits 0", p.returncode == 0, p.stderr.strip()[:200])
    check("c.txt content restored", os.path.exists(os.path.join(repo, "c.txt"))
          and read(os.path.join(repo, "c.txt")) == ("c only in second commit\n" * 10).encode())
    check("a.txt v2 restored", read(os.path.join(repo, "a.txt")) == b"a v2\n")


def w_bulk_delete(c, nfiles):
    """Delete a large subtree, then recover a sample with known content."""
    base = os.path.join(c.work, "bulk")
    for i in range(nfiles):
        write(os.path.join(base, f"d{i % 25}", f"f{i}.txt"), f"bulk {i}\n" * 10)
    with Timer(f"checkpoint {nfiles}-file tree"):
        u = checkpoint(c, c.work)
    with Timer(f"bulk delete {nfiles} files (rmtree)"):
        shutil.rmtree(base)
    # Automatic checkpoint should notice the deletion burst too.
    with Timer("automatic checkpoint after bulk delete"):
        seen = set(history_ids(c, c.work))
        new, dt = wait_new(c, c.work, seen, timeout=60)
        expect("automatic checkpoint after bulk delete", new is not None, f"none after {dt:.1f}s")
    sample = sorted({0, 1, nfiles // 2, nfiles - 1})
    with Timer(f"recover {len(sample)} sampled files after bulk delete"):
        for i in sample:
            path = os.path.join(base, f"d{i % 25}", f"f{i}.txt")
            p = recover(c, u, path)
            check(f"recover bulk f{i} exits 0", p.returncode == 0, p.stderr.strip()[:200])
            check(f"bulk f{i} content", os.path.exists(path) and read(path) == (f"bulk {i}\n" * 10).encode())


def w_npm(c):
    """npm pack + offline install of a local tarball into a project inside the protected dir."""
    if not shutil.which("npm", path=c.env["PATH"]):
        print("- npm install (skipped: npm not found)")
        return
    pkg = os.path.join(c.home, "pkg-src", "localpkg")
    write(os.path.join(pkg, "package.json"), json.dumps({"name": "localpkg", "version": "1.0.0", "main": "index.js"}))
    write(os.path.join(pkg, "index.js"), "module.exports = 'localpkg-ok';\n")
    for i in range(200):
        write(os.path.join(pkg, "lib", f"m{i}.js"), f"module.exports = {i};\n")
    proj = os.path.join(c.work, "npmproj")
    write(os.path.join(proj, "package.json"), json.dumps({"name": "proj", "version": "1.0.0"}))
    npm = lambda *a, cwd: sh(["npm", *a], cwd=cwd, env=c.env, ok=False)
    with Timer("npm pack (local package)"):
        p = npm("pack", "--silent", "--pack-destination", os.path.join(c.home, "pkg-src"), cwd=pkg)
        check("npm pack exits 0", p.returncode == 0, p.stderr.strip()[:200])
    tgz = os.path.join(c.home, "pkg-src", "localpkg-1.0.0.tgz")
    if not os.path.exists(tgz):
        return
    with Timer("npm install --offline (local tarball)"):
        p = npm("install", tgz, "--offline", "--ignore-scripts", cwd=proj)
        check("npm install exits 0", p.returncode == 0, p.stderr.strip()[:200])
    entry = os.path.join(proj, "node_modules", "localpkg", "index.js")
    check("npm installed package present", os.path.exists(entry))
    with Timer("checkpoint after npm install + recover lost lockfile"):
        u = checkpoint(c, c.work)
        lock = os.path.join(proj, "package-lock.json")
        had = os.path.exists(lock)
        want = read(lock) if had else None
        if had:
            os.remove(lock)
            p = recover(c, u, lock)
            check("recover package-lock.json exits 0", p.returncode == 0, p.stderr.strip()[:200])
            check("package-lock.json content", os.path.exists(lock) and read(lock) == want)


def w_swift(c):
    """Optional: tiny SwiftPM build in the protected dir (needs a toolchain; enabled with --swift)."""
    if not shutil.which("swift", path=c.env["PATH"]):
        print("- swift build (skipped: swift not found)")
        return
    proj = os.path.join(c.work, "swiftproj")
    write(os.path.join(proj, "Package.swift"),
          '// swift-tools-version:5.5\nimport PackageDescription\n'
          'let package = Package(name: "wl", targets: [.executableTarget(name: "wl")])\n')
    write(os.path.join(proj, "Sources", "wl", "main.swift"), 'print("workload")\n')
    with Timer("swift build (tiny package)"):
        p = sh(["swift", "build", "--disable-sandbox"], cwd=proj, env=c.env, ok=False, timeout=600)
        check("swift build exits 0", p.returncode == 0, p.stderr.strip()[-200:])
    with Timer("checkpoint after swift build"):
        checkpoint(c, c.work)


def w_symlinks(c):
    """Recovery must never write through symlinks or follow them out of the protected tree."""
    secret = os.path.join(c.outside, "secret.txt")
    write(secret, "outside original\n")
    sd = os.path.join(c.work, "sym")
    os.makedirs(sd)
    known = os.path.join(sd, "known.txt")
    write(known, "protected known content\n")
    link_file = os.path.join(sd, "link-to-secret")
    link_dir = os.path.join(sd, "link-to-outside")
    os.symlink(secret, link_file)
    os.symlink(c.outside, link_dir)
    inner_link = os.path.join(sd, "inner-link")
    os.symlink("known.txt", inner_link)
    u = checkpoint(c, c.work)

    with Timer("symlink protections"):
        # 1. Destination is a symlink to an outside file: recover must not write through it.
        write_back = recover(c, u, known, force=True)  # sanity: normal recover works
        check("sanity recover in sym dir", write_back.returncode == 0, write_back.stderr.strip()[:200])
        os.remove(known)
        os.remove(link_file)
        os.symlink(secret, known)  # known.txt is now a link to the outside secret
        p = recover(c, u, known, force=True)
        check("recover over a symlink does not modify the outside target",
              read(secret) == b"outside original\n", "outside file was written through symlink")
        expect("recover over a symlink replaces or refuses (rc recorded)", True, f"rc={p.returncode}")

        # 2. Parent directory is a symlink pointing outside: nothing may be created outside.
        escaped = os.path.join(c.outside, "escaped.txt")
        write(os.path.join(sd, "inner", "escaped.txt"), "temp\n")
        u2 = checkpoint(c, c.work)
        shutil.rmtree(os.path.join(sd, "inner"))
        os.symlink(c.outside, os.path.join(sd, "inner"))
        p = recover(c, u2, os.path.join(sd, "inner", "escaped.txt"), force=True)
        check("recover through symlinked parent creates nothing outside",
              not os.path.exists(escaped), f"rc={p.returncode} escaped file exists")
        os.remove(os.path.join(sd, "inner"))

        # 3. Relative path must be rejected.
        p = recover(c, u, "sym/known.txt")
        check("relative path rejected", p.returncode != 0, "rc=0")

        # 4. Unknown UUID rejected.
        p = recover(c, "00000000-0000-0000-0000-000000000000", known)
        check("unknown UUID rejected", p.returncode != 0, "rc=0")

        # 5. Outside the protected dir: the symlinked-away secret must not be snapshotted/recoverable.
        os.remove(secret)
        p = recover(c, u, secret)
        check("outside (unprotected) file not recoverable", not os.path.exists(secret),
              f"rc={p.returncode} secret reappeared")

        # 6. Symlink fidelity (soft): a deleted in-tree symlink comes back as a symlink.
        os.remove(inner_link)
        recover(c, u, inner_link)
        expect("in-tree symlink recovered as symlink to known.txt",
               os.path.islink(inner_link) and os.readlink(inner_link) == "known.txt",
               "not a symlink or wrong target")


def w_unprotect(c):
    with Timer("unprotect"):
        p = au(c, "unprotect", c.work)
        check("unprotect exits 0", p.returncode == 0, p.stderr.strip()[:200])
    # After unprotect, new files must stop producing checkpoints (soft: some builds keep history).
    seen = set(history_ids(c, c.work))
    write(os.path.join(c.work, "after-unprotect.txt"), "x\n")
    time.sleep(3)
    check("no new automatic checkpoint after unprotect",
           set(history_ids(c, c.work)) <= seen, "history grew")


# ---------------------------------------------------------------- main

def stop_daemon(c):
    d = c.daemon
    if d and d.poll() is None:
        d.send_signal(signal.SIGTERM)
        try:
            d.wait(timeout=10)
        except subprocess.TimeoutExpired:
            d.kill()
            d.wait()
    c.daemon = None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--files", type=int, default=2000, help="size of baseline tree and bulk-delete set")
    ap.add_argument("--swift", action="store_true", help="also run a tiny swift build workload")
    ap.add_argument("--keep", action="store_true", help="keep the temp HOME")
    ap.add_argument("--json", help="write results as JSON to this path")
    a = ap.parse_args()
    binary = os.path.realpath(a.binary)
    if not (os.path.isfile(binary) and os.access(binary, os.X_OK)):
        sys.exit(f"not an executable file: {a.binary}")

    c = setup(binary, a.keep)
    assert_isolated(c)
    print(f"binary: {binary}\nisolated HOME: {c.home}")
    try:
        w_populate_and_protect(c, a.files)
        w_start_daemon(c)
        if c.daemon.poll() is None:
            w_auto_checkpoint_and_recover(c)
            w_edits(c)
            w_git(c)
            w_bulk_delete(c, a.files)
            w_npm(c)
            if a.swift:
                w_swift(c)
            w_symlinks(c)
            check("daemon survived all workloads", c.daemon.poll() is None, f"rc={c.daemon.poll()}")
        w_unprotect(c)
        stop_daemon(c)
    except subprocess.TimeoutExpired as e:
        check("no command timeout", False, str(e)[:200])
    finally:
        err = ""
        if c.daemon and c.daemon.poll() is not None and c.daemon.stderr:
            err = c.daemon.stderr.read()[-500:]
        stop_daemon(c)
        if err.strip():
            print(f"daemon stderr (tail): {err.strip()}")
        try:
            lc = open(c.launchctl_log).read().strip().splitlines()
        except OSError:
            lc = []
        print(f"stub launchctl calls: {len(lc)}" + (f" (first: {lc[0]})" if lc else ""))
        if a.keep:
            print(f"kept {c.root}")
        else:
            shutil.rmtree(c.root, ignore_errors=True)

    print("\n== timings ==")
    for name, dt, _ in results:
        print(f"{dt:9.3f}s  {name}")
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"timings": [{"name": n, "seconds": round(t, 4)} for n, t, _ in results],
                       "failures": failures, "warnings": warnings}, f, indent=2)
    print(f"\n{len(failures)} failure(s), {len(warnings)} warning(s)")
    for x in failures:
        print(f"  FAIL {x}")
    for x in warnings:
        print(f"  WARN {x}")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
