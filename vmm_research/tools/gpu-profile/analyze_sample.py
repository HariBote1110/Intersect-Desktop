#!/usr/bin/env python3
"""Summarise a macOS `sample` report per thread (research tool for gpu-3d-e3-phase3-profile.md).

A sample line of a thread is "active" when its leaf frame is not a known kernel wait
(psynch wait, kevent, poll, semaphore wait, workq return, hv_trap, ...). CPU% is then
active samples / (duration in ms), with the sampling interval of 1 ms.

Usage: analyze_sample.py <sample-report.txt> [duration_ms=5000] [top_n=6]
"""
import re
import sys
from collections import Counter, defaultdict

WAIT_LEAVES = {
    "__psynch_cvwait", "__psynch_mutexwait", "__ulock_wait", "__ulock_wait2", "__workq_kernreturn",
    "poll", "kevent", "kevent64", "__semwait_signal", "semaphore_wait_trap", "mach_msg", "mach_msg2_trap",
    "start_wqthread", "read", "__read_nocancel", "__sendmsg", "__recvmsg", "__recvfrom", "recvfrom", "__sendto", "kqueue_wait", "swtch_pri", "nanosleep", "__select", "select", "usleep",
    "mach_msg_trap", "pthread_cond_wait", "_pthread_cond_wait", "__pthread_cond_wait", "ppoll",
    "__sigwait", "sigsuspend", "_kevent", "_psynch_cvwait", "syscall_thread_switch", "thread_switch",
}
# hv_trap is a vCPU running guest code (busy), not a host wait.
GUEST_LEAVES = {"hv_trap"}
NODE = re.compile(r"^([ +!:|]*)(\d+) (.*)$")


def leaf_name(text):
    text = text.strip()
    text = re.split(r"\s{2,}|\s+\(in ", text)[0].strip()
    return text


def parse(path, duration_ms, top_n):
    lines = open(path, errors="replace").read().splitlines()
    try:
        start = lines.index("Call graph:") + 1
        end = next(i for i in range(start, len(lines)) if lines[i].startswith("Total number in stack"))
    except (ValueError, StopIteration):
        raise SystemExit("no call graph in " + path)
    threads = []
    cur = None
    for line in lines[start:end]:
        m = re.match(r"^\s{4}(\d+) (Thread_\S+)\s*(.*)$", line)
        if m:
            cur = {"name": (m.group(3) or m.group(2)).strip(), "total": int(m.group(1)),
                   "nodes": []}
            threads.append(cur)
            continue
        if cur is None:
            continue
        m = NODE.match(line)
        if m:
            cur["nodes"].append((len(m.group(1)), int(m.group(2)), leaf_name(m.group(3))))
    report = []
    for t in threads:
        nodes = t["nodes"]
        leaves = Counter()
        for i, (col, cnt, name) in enumerate(nodes):
            has_child = False
            for j in range(i + 1, len(nodes)):
                if nodes[j][0] <= col:
                    break
                has_child = True
                break
            if not has_child:
                leaves[name] += cnt
        wait = sum(c for n, c in leaves.items() if n in WAIT_LEAVES)
        guest = sum(c for n, c in leaves.items() if n in GUEST_LEAVES)
        active = sum(leaves.values()) - wait - guest
        hot = [(n, c) for n, c in leaves.most_common() if n not in WAIT_LEAVES and n not in GUEST_LEAVES][:top_n]
        report.append((t["name"], t["total"], active, active * 100.0 / duration_ms, hot, guest * 100.0 / duration_ms))
    return report


def main():
    path = sys.argv[1]
    duration = float(sys.argv[2]) if len(sys.argv) > 2 else 5000.0
    top_n = int(sys.argv[3]) if len(sys.argv) > 3 else 6
    rows = parse(path, duration, top_n)
    print(f"# {path}")
    print("thread\tsamples\tactive_samples\tactive_cpu_pct")
    for name, total, active, pct, _, guest in rows:
        if active > 0 or guest > 0:
            print(f"{name[:60]}\t{total}\t{active}\t{pct:.1f}\tguest_run={guest:.1f}")
    print("## hottest active leaves (threads with active samples)")
    for name, total, active, pct, hot, _ in rows:
        if active < 5:
            continue
        print(f"[{name[:60]}] {pct:.1f}%")
        for n, c in hot:
            print(f"    {c}\t{n[:120]}")


if __name__ == "__main__":
    main()
