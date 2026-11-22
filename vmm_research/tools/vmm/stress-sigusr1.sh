#!/bin/bash
# Usage: [VMM_BINARY=/path/to/vmm] ./stress-sigusr1.sh [seconds [artifact-parent]]
set -euo pipefail
cd "$(dirname "$0")"
exec /usr/bin/python3 - "${1:-120}" "${2:-${TMPDIR:-/tmp}}" <<'PY'
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

duration = int(sys.argv[1])
if duration <= 0:
    sys.exit('duration must be a positive integer')
out = Path(tempfile.mkdtemp(prefix='u-sigusr1-', dir=sys.argv[2])).resolve()
print(f'artifacts: {out}', flush=True)
log = out / 'vmm.log'
fifo = out / 'stdin.fifo'
os.mkfifo(fifo)
args = ['--memory-mib', '1024', '--cpus', '2', '--screenshot', str(out / 'frame.png')]
vars_path = str(out / 'vars.fd')
if override := os.environ.get('VMM_BINARY'):
    binary = str(Path(override).resolve(strict=True))
    subprocess.run(['/usr/bin/codesign', '-s', '-', '-f', '--entitlements',
                    'vmm.entitlements', binary], check=True)
    # run-firmware.sh always builds its own binary; mirror its boot arguments.
    command = [binary, '--firmware', '../../external/aavmf-0.0.202605/usr/share/AAVMF/QEMU_EFI.fd',
               '--vars', vars_path, *args]
else:
    binary = '.build/debug/vmm'
    command = ['./run-firmware.sh', vars_path, *args]

# Keep the FIFO's writer open, but give the VMM only the read end.
hold = os.open(fifo, os.O_RDWR)
stop = threading.Event()
sender = None
vm = None
try:
    with fifo.open('rb') as stdin, log.open('wb') as stdout:
        vm = subprocess.Popen(command, stdin=stdin, stdout=stdout,
                              stderr=subprocess.STDOUT, start_new_session=True)

    # The launcher execs vmm in place. Require both our child's PID/PPID and
    # the vmm command line so we never signal the build or another VM.
    for _ in range(600):
        if vm.poll() is not None:
            sys.exit(f'FAIL: launcher exited ({vm.returncode}); see {log}')
        rows = subprocess.check_output(['ps', '-ww', '-axo', 'pid,ppid,command'], text=True)
        if any(row.split(None, 2)[:2] == [str(vm.pid), str(os.getpid())]
               and row.split(None, 2)[2].startswith(binary + ' --firmware ')
               for row in rows.splitlines()):
            break
        time.sleep(0.2)
    else:
        sys.exit(f'FAIL: vmm did not start; see {log}')
    print(f'vmm PID: {vm.pid}; waiting 20 s for BdsDxe', flush=True)
    time.sleep(20)
    if vm.poll() is not None:
        sys.exit(f'FAIL: vmm exited before stress ({vm.returncode}); see {log}')

    def flood():
        while not stop.is_set():
            try:
                os.kill(vm.pid, signal.SIGUSR1)
            except ProcessLookupError:
                return

    streak = True
    previous = 0
    started = time.monotonic()
    sender = threading.Thread(target=flood)
    sender.start()
    checkpoints = list(range(5, duration, 5)) + [duration]
    for elapsed in checkpoints:
        time.sleep(max(0, started + elapsed - time.monotonic()))
        count = len(re.findall(rb'screenshot [0-9]+ \(SIGUSR1\)', log.read_bytes()))
        print(f'{elapsed:3d}s: {count}', flush=True)
        streak = streak and count > previous
        previous = count
    stop.set()
    sender.join()

    running = vm.poll() is None
    if running:
        vm.terminate()
        try:
            vm.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
    if streak and running and vm.returncode in (0, 128 + signal.SIGTERM):
        print(f'PASS: screenshot counts increased and vmm exited ({vm.returncode})')
    else:
        print(f'FAIL: counts increased at every checkpoint: {streak}; '
              f'exit status after SIGTERM: {vm.returncode}', flush=True)
        if vm.poll() is None:
            subprocess.run(['/usr/bin/sample', str(vm.pid), '5', '-file', str(out / 'sample.txt')],
                           stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT, check=False)
        sys.exit(1)
finally:
    stop.set()
    if sender is not None:
        sender.join()
    if vm is not None and vm.poll() is None:
        vm.kill()
        vm.wait()
    os.close(hold)
PY
