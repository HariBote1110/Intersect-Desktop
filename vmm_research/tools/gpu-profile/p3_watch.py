#!/usr/bin/env python3
"""Host-side watcher for one Phase-3 profiling boot of win-e0 (research tool).

The guest bench writes its loop log inside the guest disk, which the host cannot read
while the VM runs. The host can see the render server, though: each d3d11bench run
creates its swapchain, which the VMM log records as
  "npt: shared: exported blob_id=N 1280x720 ... (ctx C)" from virgl_render_server[PID].
That line marks the start of a run (T), about 1 s before the scene windows open
(measured in e3p2-1: present measure ~[T+1.5, T+11.5], tris ~[T+13.5, T+23.5],
fill ~[T+25.5, T+35.5]). The watcher uses T and the render server PID of that run:
  - run 2: `sample` of secant (present, tris, fill windows) and of the render server,
  - run 4: `xctrace` Metal System Trace of the render server over the fill window.
It also keeps a CPU timeline (top, instantaneous; ps cumulative time) of secant and
its virgl_render_server children, and the shutdown fallback: 'power' to the control
FIFO 60 s after the 5th run's swapchain (the guest shuts itself down after the loop),
then SIGKILL of secant 3 minutes after that.

Usage: p3_watch.py <secant-pid> <vmm-log> <result-dir> <control-fifo>
"""
import os
import re
import signal
import subprocess
import sys
import threading
import time

SP = int(sys.argv[1])
VMM_LOG = sys.argv[2]
RES = sys.argv[3]
FIFO = sys.argv[4]
HOST = os.path.join(RES, "host")
CPU_TXT = os.path.join(RES, "cpu", "cpu-timeline.txt")
EVENT_LOG = os.path.join(RES, "watch-events.txt")
for d in (HOST, os.path.join(RES, "cpu"), os.path.join(RES, "xctrace")):
    os.makedirs(d, exist_ok=True)

DEADLINE = time.time() + 35 * 60
snap_lock = threading.Lock()
snap = {"secant": None, "render": {}}
EXPORT_RE = re.compile(r"virgl_render_server\[(\d+)\].*exported blob_id=\d+ 1280x720 .*\(ctx (\d+)\)")


def event(msg):
    with open(EVENT_LOG, "a") as f:
        f.write(f"{time.time():.3f} {time.strftime('%H:%M:%S')} {msg}\n")


def secant_alive():
    try:
        os.kill(SP, 0)
        return True
    except OSError:
        return False


def render_children():
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,comm="], capture_output=True, text=True).stdout
    pids = []
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[1] == str(SP) and "virgl" in parts[2]:
            pids.append(int(parts[0]))
    return pids


def top_snapshot():
    out = subprocess.run(["top", "-l", "2", "-s", "1", "-stats", "pid,cpu,command", "-o", "cpu", "-n", "80"],
                         capture_output=True, text=True).stdout
    blocks = re.split(r"(?m)^\s*PID\s+%CPU\s+COMMAND\s*$", out)
    if len(blocks) < 3:
        return None
    secant = None
    render = {}
    rch = set(render_children())
    for line in blocks[-1].splitlines():
        m = re.match(r"^\s*(\d+)\s+([\d.]+)\s+(.*)$", line)
        if not m:
            continue
        pid, cpu = int(m.group(1)), float(m.group(2))
        if pid == SP:
            secant = cpu
        elif pid in rch:
            render[pid] = cpu
    return secant, render


def cpu_loop():
    while secant_alive():
        try:
            res = top_snapshot()
            if res is not None:
                with snap_lock:
                    snap["secant"], snap["render"] = res
                pids = [SP] + render_children()
                cum = subprocess.run(["ps", "-o", "time=", "-p", ",".join(map(str, pids))],
                                     capture_output=True, text=True).stdout.split()
                with open(CPU_TXT, "a") as f:
                    f.write(f"{time.strftime('%H:%M:%S')} secant_inst={snap['secant']} "
                            f"render_inst={sorted(snap['render'].items())} cum_time={' '.join(cum)}\n")
        except Exception as e:
            event(f"cpu sampler error: {e}")
        time.sleep(3)


def spawn(args, log_path):
    f = open(log_path, "w")
    return subprocess.Popen(args, stdout=f, stderr=subprocess.STDOUT)


def do_sample(run, scene, pid, who):
    name = "secant" if who == "secant" else "render"
    path = os.path.join(HOST, f"run{run}-{scene}-{name}.txt")
    p = spawn(["sample", str(pid), "5", "-file", path], path + ".stderr")
    event(f"sample {name} pid={pid} run{run} {scene} (pid {p.pid})")


def do_xctrace(run, scene, pid):
    out = os.path.join(RES, "xctrace", f"run{run}-{scene}.trace")
    p = spawn(["xcrun", "xctrace", "record", "--template", "Metal System Trace",
               "--attach", str(pid), "--time-limit", "8s", "--output", out, "--no-prompt"],
              os.path.join(RES, "xctrace", f"run{run}-{scene}.log"))
    event(f"xctrace pid={pid} run{run} {scene} (pid {p.pid}) -> {out}")


def fifo_power():
    subprocess.run(["timeout", "5", "sh", "-c", f'echo power > "{FIFO}"'], check=False)
    event("wrote power to control FIFO")


def main():
    seen_ctx = set()
    runs = 0
    pending = []
    last_run_t = None
    power_sent = False
    threading.Thread(target=cpu_loop, daemon=True).start()
    event(f"watcher start secant={SP} vmm-log={VMM_LOG}")
    while True:
        if not secant_alive():
            event("secant exited")
            break
        now = time.time()
        if now > DEADLINE:
            event("deadline reached: power, then kill")
            fifo_power()
            time.sleep(180)
            if secant_alive():
                os.kill(SP, signal.SIGKILL)
                event("killed secant at deadline")
            break
        try:
            with open(VMM_LOG, errors="replace") as f:
                text = f.read()
        except OSError:
            text = ""
        for m in EXPORT_RE.finditer(text):
            rpid, ctx = int(m.group(1)), int(m.group(2))
            if ctx in seen_ctx:
                continue
            seen_ctx.add(ctx)
            runs += 1
            t0 = time.time()
            last_run_t = t0
            event(f"bench run {runs} swapchain ctx={ctx} render pid={rpid}")
            if runs == 2:
                pending.append((t0 + 4, lambda p=rpid: do_xctrace(2, "present", p)))
            if runs == 3:
                pending.append((t0 + 15, lambda p=rpid: do_xctrace(3, "tris", p)))
            if runs == 5:
                pending += [(t0 + 4, lambda p=rpid: do_sample(5, "present", SP, "secant")),
                            (t0 + 4, lambda p=rpid: do_sample(5, "present", p, "render")),
                            (t0 + 16, lambda p=rpid: do_sample(5, "tris", SP, "secant")),
                            (t0 + 16, lambda p=rpid: do_sample(5, "tris", p, "render")),
                            (t0 + 28, lambda p=rpid: do_sample(5, "fill", SP, "secant")),
                            (t0 + 28, lambda p=rpid: do_sample(5, "fill", p, "render"))]
        pending.sort(key=lambda x: x[0])
        while pending and pending[0][0] <= time.time():
            _, fn = pending.pop(0)
            try:
                fn()
            except Exception as e:
                event(f"action error: {e}")
        if runs >= 5 and last_run_t is not None:
            waited = time.time() - last_run_t
            if waited > 150 and not power_sent:
                power_sent = True
                fifo_power()
            if waited > 330:
                os.kill(SP, signal.SIGKILL)
                event("guest did not stop: killed secant")
                break
        time.sleep(0.1)
    event("watcher end")


if __name__ == "__main__":
    main()
