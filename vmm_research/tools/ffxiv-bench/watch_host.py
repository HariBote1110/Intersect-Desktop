#!/usr/bin/env python3
"""Host-side resource watcher and watchdog for FFXIV benchmark runs on win-e0.

Samples secant, its virgl_render_server child processes, and WindowServer every
3 seconds using `top -l 2 -s 1` and `ps`, writing rows to `<result-dir>/host-cpu.csv`.
Also enforces a wall-clock watchdog deadline by sending `power` to the control
FIFO and escalating to SIGKILL after 120 seconds if secant has not exited.
"""

from __future__ import annotations

import argparse
from collections import defaultdict, deque
import csv
import os
import re
import signal
import subprocess
import sys
import threading
import time


TOP_HEADER_RE = re.compile(r"(?m)^\s*PID\s+%CPU\s+COMMAND\s*$")
TOP_ROW_RE = re.compile(r"^\s*(\d+)\s+([\d.]+)\s+(.*)$")
FFXIV_VIRGL_RE = re.compile(
    r"virgl_render_server\[(\d+)\].*created Neptune context \d+ \(ffxiv_dx11\.exe\)"
)


def parse_ps_time(text: str) -> float:
    """Convert `ps -o time=` format (`[[DD-]HH:]MM:SS.cc`) to seconds."""
    text = text.strip()
    if not text:
        return 0.0
    days = 0
    if "-" in text:
        day_part, text = text.split("-", 1)
        days = int(day_part)
    parts = text.split(":")
    if len(parts) == 2:
        hours = 0
        minutes = int(parts[0])
        seconds = float(parts[1])
    elif len(parts) == 3:
        hours = int(parts[0])
        minutes = int(parts[1])
        seconds = float(parts[2])
    else:
        return 0.0
    return days * 86400.0 + hours * 3600.0 + minutes * 60.0 + seconds


def process_alive(pid: int) -> bool:
    """Return True if the process with `pid` still exists."""
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def query_ps_processes(secant_pid: int) -> tuple[dict[int, tuple[int, float]], list[int], int | None]:
    """Return (proc_stats, virgl_pids, windowserver_pid).

    proc_stats maps pid -> (rss_kib, cum_cpu_seconds).
    virgl_pids includes all descendant processes of secant_pid whose command contains 'virgl'.
    """
    out = subprocess.run(
        ["ps", "-axo", "pid=,ppid=,rss=,time=,comm="],
        capture_output=True,
        text=True,
        check=False,
    ).stdout
    proc_stats: dict[int, tuple[int, float]] = {}
    children_by_ppid: dict[int, list[int]] = defaultdict(list)
    comm_by_pid: dict[int, str] = {}
    ws_pid: int | None = None
    for line in out.splitlines():
        parts = line.split(None, 4)
        if len(parts) < 5:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            rss_kib = int(parts[2])
            cum_s = parse_ps_time(parts[3])
        except ValueError:
            continue
        comm = parts[4].strip()
        proc_stats[pid] = (rss_kib, cum_s)
        children_by_ppid[ppid].append(pid)
        comm_by_pid[pid] = comm
        if ws_pid is None and os.path.basename(comm) == "WindowServer":
            ws_pid = pid

    virgl_pids: list[int] = []
    visited: set[int] = {secant_pid}
    queue: deque[int] = deque(children_by_ppid.get(secant_pid, ()))
    while queue:
        child = queue.popleft()
        if child in visited:
            continue
        visited.add(child)
        if "virgl" in comm_by_pid.get(child, ""):
            virgl_pids.append(child)
        for grand in children_by_ppid.get(child, ()):
            if grand not in visited:
                queue.append(grand)

    return proc_stats, virgl_pids, ws_pid


def query_top_cpu() -> dict[int, float] | None:
    """Sample instantaneous %CPU for all processes via `top -l 2 -s 1`."""
    out = subprocess.run(
        ["top", "-l", "2", "-s", "1", "-stats", "pid,cpu,command", "-o", "cpu"],
        capture_output=True,
        text=True,
        check=False,
    ).stdout
    blocks = TOP_HEADER_RE.split(out)
    if len(blocks) < 3:
        return None
    cpu_by_pid: dict[int, float] = {}
    for line in blocks[-1].splitlines():
        match = TOP_ROW_RE.match(line)
        if not match:
            continue
        cpu_by_pid[int(match.group(1))] = float(match.group(2))
    return cpu_by_pid


def send_fifo_power(fifo_path: str, log_event) -> None:
    """Attempt to write `power` to `fifo_path` without blocking indefinitely."""
    deadline = time.time() + 5.0
    while time.time() < deadline:
        try:
            fd = os.open(fifo_path, os.O_WRONLY | os.O_NONBLOCK)
            try:
                os.write(fd, b"power\n")
            finally:
                os.close(fd)
            log_event("sent 'power' to control FIFO")
            return
        except OSError as exc:
            log_event(f"waiting to open control FIFO: {exc}")
            time.sleep(0.25)
    log_event("failed to send 'power' to control FIFO within 5 s")


def sampler_loop(
    secant_pid: int,
    csv_path: str,
    start_time: float,
    stop_event: threading.Event,
    log_event,
) -> None:
    """Sample host CPU and memory every 3 seconds until secant exits."""
    retired_virgl_cpu = 0.0
    last_virgl_cpu: dict[int, float] = {}

    with open(csv_path, "w", newline="", encoding="utf-8") as csv_file:
        writer = csv.writer(csv_file)
        writer.writerow([
            "timestamp",
            "elapsed_s",
            "secant_cpu_pct",
            "secant_cum_cpu_s",
            "secant_rss_kib",
            "virgl_cpu_pct",
            "virgl_cum_cpu_s",
            "virgl_rss_kib",
            "virgl_worker_count",
            "windowserver_cpu_pct",
        ])
        csv_file.flush()

        while not stop_event.is_set() and process_alive(secant_pid):
            try:
                top_cpu = query_top_cpu()
                proc_stats, virgl_pids, ws_pid = query_ps_processes(secant_pid)
                if top_cpu is not None and secant_pid in proc_stats:
                    secant_rss_kib, secant_cum_s = proc_stats[secant_pid]
                    secant_cpu = top_cpu.get(secant_pid, 0.0)

                    live_virgl = set(virgl_pids)
                    for gone_pid in list(last_virgl_cpu.keys()):
                        if gone_pid not in live_virgl:
                            retired_virgl_cpu += last_virgl_cpu.pop(gone_pid)

                    virgl_cpu = 0.0
                    virgl_cum_live = 0.0
                    virgl_rss_kib = 0
                    for vpid in virgl_pids:
                        virgl_cpu += top_cpu.get(vpid, 0.0)
                        vrss, vcum = proc_stats.get(vpid, (0, 0.0))
                        last_virgl_cpu[vpid] = vcum
                        virgl_cum_live += vcum
                        virgl_rss_kib += vrss

                    ws_cpu = top_cpu.get(ws_pid, 0.0) if ws_pid is not None else 0.0
                    now = time.time()
                    writer.writerow([
                        time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(now)),
                        f"{now - start_time:.2f}",
                        f"{secant_cpu:.1f}",
                        f"{secant_cum_s:.2f}",
                        secant_rss_kib,
                        f"{virgl_cpu:.1f}",
                        f"{retired_virgl_cpu + virgl_cum_live:.2f}",
                        virgl_rss_kib,
                        len(virgl_pids),
                        f"{ws_cpu:.1f}",
                    ])
                    csv_file.flush()
            except Exception as exc:  # pragma: no cover - defensive host sampler guard
                log_event(f"sampler error: {exc}")

            stop_event.wait(3.0)


def _run_sample_capture(pid: int, duration_s: int, out_path: str, log_event) -> None:
    """Invoke macOS `sample` on `pid` and write output to `out_path`."""
    log_event(f"starting sample pid={pid} duration={duration_s}s -> {out_path}")
    try:
        res = subprocess.run(
            ["sample", str(pid), str(duration_s), "-file", out_path],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            err = (res.stderr or res.stdout or "").strip().splitlines()
            tail = err[-1] if err else ""
            log_event(f"sample pid={pid} exited rc={res.returncode}: {tail}")
        else:
            log_event(f"finished sample pid={pid} -> {out_path}")
    except Exception as exc:  # pragma: no cover - defensive host sampler guard
        log_event(f"sample pid={pid} failed: {exc}")


class ProfileMonitor:
    """Watch vmm.log for ffxiv_dx11.exe virgl worker and trigger parallel `sample` captures."""

    def __init__(self, secant_pid: int, vmm_log: str, result_dir: str, log_event) -> None:
        self.secant_pid = secant_pid
        self.vmm_log = vmm_log
        self.result_dir = result_dir
        self.log_event = log_event
        self.offset = 0
        self.remainder = ""
        self.ffxiv_virgl_pid: int | None = None
        self.t_ffxiv: float | None = None
        self.windows: list[tuple[float, str, bool]] = [
            (180.0, "", False),
            (260.0, "-2", False),
        ]
        self.threads: list[threading.Thread] = []

    def _poll_vmm_log(self) -> None:
        if self.ffxiv_virgl_pid is not None or not os.path.isfile(self.vmm_log):
            return
        try:
            with open(self.vmm_log, "r", encoding="utf-8", errors="replace") as fh:
                fh.seek(self.offset)
                chunk = fh.read()
                self.offset = fh.tell()
        except OSError:
            return
        if not chunk:
            return
        text = self.remainder + chunk
        lines = text.splitlines(keepends=True)
        if lines and not lines[-1].endswith(("\n", "\r")):
            self.remainder = lines.pop()
        else:
            self.remainder = ""
        for line in lines:
            match = FFXIV_VIRGL_RE.search(line)
            if match:
                self.ffxiv_virgl_pid = int(match.group(1))
                self.t_ffxiv = time.time()
                self.log_event(
                    f"detected ffxiv_dx11.exe virgl worker pid={self.ffxiv_virgl_pid}"
                )
                break

    def step(self) -> None:
        """Poll log if needed and trigger scheduled parallel `sample` captures."""
        self._poll_vmm_log()
        if self.ffxiv_virgl_pid is None or self.t_ffxiv is None:
            return
        now = time.time()
        for idx, (offset_s, suffix, triggered) in enumerate(self.windows):
            if triggered or now < self.t_ffxiv + offset_s:
                continue
            self.windows[idx] = (offset_s, suffix, True)
            if not process_alive(self.secant_pid) or not process_alive(self.ffxiv_virgl_pid):
                self.log_event(
                    f"skipping sample window +{int(offset_s)}s: "
                    f"secant_alive={process_alive(self.secant_pid)} "
                    f"virgl_alive={process_alive(self.ffxiv_virgl_pid)}"
                )
                continue
            virgl_out = os.path.join(self.result_dir, f"sample-ffxiv-virgl{suffix}.txt")
            secant_out = os.path.join(self.result_dir, f"sample-secant{suffix}.txt")
            t_virgl = threading.Thread(
                target=_run_sample_capture,
                args=(self.ffxiv_virgl_pid, 5, virgl_out, self.log_event),
                daemon=True,
            )
            t_secant = threading.Thread(
                target=_run_sample_capture,
                args=(self.secant_pid, 5, secant_out, self.log_event),
                daemon=True,
            )
            t_virgl.start()
            t_secant.start()
            self.threads.extend((t_virgl, t_secant))

    def join(self, timeout: float = 15.0) -> None:
        """Wait for any running sample capture threads to complete."""
        for th in self.threads:
            th.join(timeout=timeout)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Monitor secant host CPU/RSS and enforce a watchdog deadline."
    )
    parser.add_argument("secant_pid", type=int, help="PID of the secant VMM process")
    parser.add_argument("vmm_log", help="Path to the VMM log file")
    parser.add_argument("result_dir", help="Result directory where host-cpu.csv is written")
    parser.add_argument("control_fifo", help="Path to secant --control-fifo")
    parser.add_argument(
        "--timeout-min",
        type=float,
        default=25.0,
        help="Watchdog deadline in minutes before power button + SIGKILL (default: 25)",
    )
    parser.add_argument(
        "--profile",
        action="store_true",
        help="Detect ffxiv_dx11.exe virgl worker and run parallel macOS sample captures",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    os.makedirs(args.result_dir, exist_ok=True)
    csv_path = os.path.join(args.result_dir, "host-cpu.csv")
    event_log = os.path.join(args.result_dir, "watch-events.log")
    log_lock = threading.Lock()

    def log_event(message: str) -> None:
        line = f"{time.strftime('%Y-%m-%dT%H:%M:%S')} {message}\n"
        with log_lock:
            with open(event_log, "a", encoding="utf-8") as fh:
                fh.write(line)

    start_time = time.time()
    deadline = start_time + args.timeout_min * 60.0
    stop_event = threading.Event()
    profiler = (
        ProfileMonitor(args.secant_pid, args.vmm_log, args.result_dir, log_event)
        if args.profile
        else None
    )

    log_event(
        f"watcher started secant_pid={args.secant_pid} vmm_log={args.vmm_log} "
        f"timeout_min={args.timeout_min} profile={args.profile}"
    )
    sampler = threading.Thread(
        target=sampler_loop,
        args=(args.secant_pid, csv_path, start_time, stop_event, log_event),
        daemon=True,
    )
    sampler.start()

    try:
        while process_alive(args.secant_pid):
            if profiler is not None:
                profiler.step()
            if time.time() >= deadline:
                log_event("watchdog deadline reached: requesting ACPI power off")
                send_fifo_power(args.control_fifo, log_event)
                kill_at = time.time() + 120.0
                while time.time() < kill_at and process_alive(args.secant_pid):
                    time.sleep(1.0)
                if process_alive(args.secant_pid):
                    log_event("secant still alive 120 s after power request: sending SIGKILL")
                    try:
                        os.kill(args.secant_pid, signal.SIGKILL)
                    except OSError as exc:
                        log_event(f"SIGKILL failed: {exc}")
                break
            time.sleep(1.0)
    finally:
        stop_event.set()
        sampler.join(timeout=5.0)
        if profiler is not None:
            profiler.join(timeout=15.0)
        log_event("watcher stopped")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
