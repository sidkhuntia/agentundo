#!/usr/bin/env python3
"""Interactive foreground-TTY test for `agentundo wrap -- cmd`.

Runs the existing debug binary under a pty (pty.fork), with a disposable HOME
and a hard timeout. Checks that the wrapped command:
  * has a controlling terminal on stdin/stdout/stderr
  * is in the foreground process group (tcgetpgrp(0) == getpgrp())
  * sees stdin echo + canonical mode enabled, and can read a typed line
  * propagates its exit status through wrap
"""
import errno, os, pty, select, shutil, signal, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BINARY = os.environ.get("AGENTUNDO", os.path.join(ROOT, ".build", "debug", "agentundo"))
TIMEOUT = float(os.environ.get("TERMINAL_TEST_TIMEOUT", "20"))
EXIT_CODE = 7

CHILD = r"""
import os, sys, termios
def out(s): os.write(1, (s + "\n").encode())
tty = [os.isatty(i) for i in (0, 1, 2)]
out("TTY=" + ",".join(map(str, tty)))
try:
    fg = os.tcgetpgrp(0)
    out("FG=%d PGRP=%d SAME=%s" % (fg, os.getpgrp(), fg == os.getpgrp()))
except OSError as e:
    out("FG=error:%s" % e)
try:
    lflag = termios.tcgetattr(0)[3]
    out("ECHO=%s ICANON=%s" % (bool(lflag & termios.ECHO), bool(lflag & termios.ICANON)))
except Exception as e:
    out("ECHO=error:%s" % e)
out("READY")
line = sys.stdin.readline()
out("GOT=" + repr(line))
sys.exit(@CODE@)
""".replace("@CODE@", str(EXIT_CODE))


def main():
    if not os.access(BINARY, os.X_OK):
        print("missing binary: %s (run swift build)" % BINARY); return 2
    home = tempfile.mkdtemp(prefix="agentundo-tty.", dir="/private/tmp")
    repo = os.path.join(home, "repo")
    os.mkdir(repo)
    env = {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm", "LANG": "C"}
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(repo)
        os.execve(BINARY, [BINARY, "wrap", "--", sys.executable, "-c", CHILD], env)
    failures, buf = [], b""
    deadline = time.time() + TIMEOUT

    def pump(until=None):
        nonlocal buf
        while time.time() < deadline:
            if until is not None and until in buf:
                return True
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                try:
                    d = os.read(fd, 4096)
                except OSError as e:
                    if e.errno == errno.EIO: return False
                    raise
                if not d: return False
                buf += d
        return False

    def check(name, ok, detail=""):
        print("%s %s %s" % ("ok  " if ok else "FAIL", name, "" if ok else detail))
        if not ok: failures.append(name)

    status = None
    try:
        got_ready = pump(b"READY")
        text = buf.decode(errors="replace")
        check("child reached READY", got_ready, "output so far: %r" % text)
        if got_ready:
            try:
                pg = os.tcgetpgrp(fd)
                check("master tcgetpgrp is a live pgrp", pg > 0)
            except OSError as e:
                check("master tcgetpgrp", False, str(e)); pg = None
            check("stdin/stdout/stderr are ttys", "TTY=True,True,True" in text, text)
            check("child in foreground pgrp (tcgetpgrp(0)==getpgrp())", "SAME=True" in text, text)
            if pg is not None:
                import re
                m = re.search(r"PGRP=(\d+)", text)
                check("master foreground pgrp == child pgrp", bool(m) and int(m.group(1)) == pg,
                      "child pgrp=%s master fg=%s" % (m and m.group(1), pg))
            check("stdin ECHO on", "ECHO=True" in text, text)
            check("stdin ICANON on", "ICANON=True" in text, text)
            before = len(buf)
            os.write(fd, b"hello\n")
            pump(b"GOT=")
            pump(b"GOT='hello\\n'")
            tail = buf[before:].decode(errors="replace")
            check("typed input echoed by tty", tail.startswith("hello"), tail)
            check("child read typed line", "GOT='hello\\n'" in tail, tail)
        # wait for exit
        while time.time() < deadline:
            p, st = os.waitpid(pid, os.WNOHANG)
            if p:
                status = st; break
            pump()
            time.sleep(0.05)
        if status is None:
            check("wrap exited before timeout", False, "timeout after %ss" % TIMEOUT)
        else:
            check("wrap exit status == %d" % EXIT_CODE,
                  os.WIFEXITED(status) and os.WEXITSTATUS(status) == EXIT_CODE,
                  "raw status %r" % status)
    finally:
        if status is None:
            try: os.killpg(pid, signal.SIGKILL)
            except OSError: pass
            try: os.kill(pid, signal.SIGKILL)
            except OSError: pass
            try: os.waitpid(pid, 0)
            except OSError: pass
        try: os.close(fd)
        except OSError: pass
        shutil.rmtree(home, ignore_errors=True)
    if failures:
        print("FAILED: " + "; ".join(failures)); return 1
    print("PASS"); return 0


if __name__ == "__main__":
    sys.exit(main())
