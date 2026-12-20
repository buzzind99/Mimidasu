#!/usr/bin/env python3
"""Run a command under a wall-clock bound, capturing output to a log file.

Usage: run_bounded.py <limit_s> <log_path> <cmd...>

Exit code is the command's (signal deaths normalized to 128+signal),
or 124 when the bound expires. Expiry -- and SIGINT/SIGTERM delivered to
this wrapper -- escalate against the child's whole process group: the
forwarded signal (or SIGTERM on expiry), a grace period, then SIGKILL,
waiting until the group is actually gone (or the grace cap burns out)
so a leader that dies on SIGTERM cannot orphan a grandchild that
ignored it. A hung xcodebuild and the test host it spawned therefore
die together instead of wedging the calling script forever.
"""
import math
import os
import signal
import subprocess
import sys
import time

GRACE_S = 10.0
POLL_S = 0.05


def group_exists(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except (ProcessLookupError, PermissionError):
        return False
    return True


def signal_group(pgid: int, sig: int) -> bool:
    try:
        os.killpg(pgid, sig)
    except ProcessLookupError:
        return False
    return True


def wait_group_gone(pgid: int, timeout: float) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not group_exists(pgid):
            return True
        time.sleep(POLL_S)
    return not group_exists(pgid)


def normalized(rc: int) -> int:
    return 128 - rc if rc < 0 else rc


def usage() -> int:
    print("usage: run_bounded.py <limit_s> <log_path> <cmd...>", file=sys.stderr)
    return 2


def main() -> int:
    if len(sys.argv) < 4:
        return usage()
    try:
        limit = float(sys.argv[1])
    except ValueError:
        return usage()
    if not math.isfinite(limit) or limit <= 0:
        return usage()
    log_path = sys.argv[2]
    cmd = sys.argv[3:]

    received: list[int] = []
    holder: dict[str, subprocess.Popen] = {}

    def forward(signum: int, _frame) -> None:
        received.append(signum)
        proc = holder.get("proc")
        if proc is not None:
            signal_group(proc.pid, signum)

    signal.signal(signal.SIGINT, forward)
    signal.signal(signal.SIGTERM, forward)

    with open(log_path, "w") as log:
        try:
            proc = subprocess.Popen(
                cmd,
                stdout=log,
                stderr=subprocess.STDOUT,
                stdin=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as exc:
            print(f"run_bounded: cannot start {cmd[0]}: {exc}", file=sys.stderr)
            return 127
        holder["proc"] = proc
        if received:
            signal_group(proc.pid, received[0])

        deadline = time.monotonic() + limit
        timed_out = False
        kill_sent_at: float | None = None
        while True:
            rc = proc.poll()
            if rc is not None:
                if timed_out or received:
                    # The leader is reaped; give any group member it leaves
                    # behind the rest of the grace to act on the TERM (or
                    # forwarded signal), then SIGKILL what remains so
                    # nothing keeps running against the log/locks.
                    if group_exists(proc.pid) and not wait_group_gone(proc.pid, GRACE_S):
                        signal_group(proc.pid, signal.SIGKILL)
                        wait_group_gone(proc.pid, GRACE_S)
                    return 124 if timed_out else 128 + received[0]
                # Natural leader exit: normally the group is already gone
                # (one probe syscall). A leader that crashed leaving a
                # same-group grandchild behind gets the same TERM/grace/KILL
                # cleanup so nothing outlives the attempt into the caller's
                # next step.
                if group_exists(proc.pid):
                    signal_group(proc.pid, signal.SIGTERM)
                    if not wait_group_gone(proc.pid, GRACE_S):
                        signal_group(proc.pid, signal.SIGKILL)
                        wait_group_gone(proc.pid, GRACE_S)
                return normalized(rc)
            now = time.monotonic()
            if received and kill_sent_at is None:
                kill_sent_at = now
            if not timed_out and not received and now >= deadline:
                timed_out = True
                kill_sent_at = now
                signal_group(proc.pid, signal.SIGTERM)
            elif (
                kill_sent_at is not None
                and now >= kill_sent_at + GRACE_S
            ):
                # Grace expired with the leader (or its group) still alive:
                # SIGKILL the group, wait briefly for it to vanish, then
                # report the outcome either way -- an unkillable leader
                # cannot be waited on forever.
                signal_group(proc.pid, signal.SIGKILL)
                wait_group_gone(proc.pid, GRACE_S)
                return 124 if timed_out else 128 + received[0]
            time.sleep(POLL_S)


if __name__ == "__main__":
    sys.exit(main())
