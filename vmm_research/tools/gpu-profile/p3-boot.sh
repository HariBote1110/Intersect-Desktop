#!/bin/bash
# One Phase-3 profiling boot: win-e0 + e3p2-1.iso (the same bench as E3 phase 2), the frozen
# binary secant-40fc340 (signed with the hypervisor entitlement), and the host watcher p3_watch.py.
# The guest writes its results to C:\e0\out\e3p2-1 on the disk image; they are copied out
# after the VM has stopped (the disk is mounted read-only, then detached).
# Usage: p3-boot.sh <tag, e.g. boot2>
set -u
TAG=${1:?tag}
REPO=/Users/yuki/GitHub/Intersect-Desktop
EXT=$REPO/vmm_research/external
WIN=$EXT/images/win-e0
BIN=$EXT/e0-downloads/results/secant-p3/secant-40fc340
PREFIX=$EXT/gpu-deps/prefix
ISO=$EXT/e0-downloads/e3p2-1.iso
SHARE=$EXT/e0-downloads/share
RES=$EXT/e0-downloads/results/secant-p3/$TAG
FIFO=$WIN/ctl.fifo
VMMLOG=$RES/vmm-logs/vmm-$TAG.log
WATCH=$REPO/vmm_research/tools/gpu-profile/p3_watch.py
mkdir -p "$RES/vmm-logs" "$RES/cpu" "$RES/host"

if ps -axo command | grep -v grep | grep -q "win-e0/disk.img"; then echo "win-e0 disk in use"; exit 1; fi
if [ -d /Volumes/Untitled/e0 ]; then echo "guest disk still mounted"; exit 1; fi
BACKUP=$WIN/efi-vars-before-p3-$TAG.fd
cp -c "$WIN/efi-vars.fd" "$BACKUP" || exit 1
echo "binary=$BIN" > "$RES/meta.txt"
shasum "$BIN" >> "$RES/meta.txt"
echo "iso=$ISO start=$(date +%FT%T)" >> "$RES/meta.txt"

SECANT_VIRTIO_TRACE=0 caffeinate -dimsu "$BIN" \
  --firmware "$REPO/vmm_research/firmware/SECANT_EFI.fd" --vars "$WIN/efi-vars.fd" \
  --nvme "$WIN/disk.img" --cpus 4 --memory-mib 8192 --usb-input --usb-net --usb-cdrom "$ISO" \
  --virtio-gpu 1920x1080 --virtio-gpu-3d --gpu-boot-framebuffer --display-size 1920x1080 \
  --control-fifo "$FIFO" --share "$SHARE" --gpu-deps "$PREFIX" \
  > "$VMMLOG" 2>&1 &
CAF=$!
# caffeinate execs the binary in this setup, so $CAF is the secant process itself.
sleep 3
if ! kill -0 $CAF 2>/dev/null; then echo "secant did not start"; exit 1; fi
echo "secant=$CAF" > "$RES/cpu/pids.txt"
python3 "$WATCH" "$CAF" "$VMMLOG" "$RES" "$FIFO" > "$RES/watch-stdout.txt" 2>&1 &
WPID=$!
wait $CAF
echo "secant exit $? at $(date +%FT%T)" >> "$RES/cpu/pids.txt"
kill $WPID 2>/dev/null; wait $WPID 2>/dev/null

# Copy the guest results out of the disk image (read-only).
DEV=$(hdiutil attach -readonly -nomount "$WIN/disk.img" | head -1 | awk '{print $1}')
diskutil mountDisk readOnly "$DEV" > /dev/null 2>&1
sleep 2
GUESTE0=$(ls -d /Volumes/*/e0/out 2>/dev/null | head -1)
if [ -n "$GUESTE0" ]; then
  mkdir -p "$RES/guest-out"
  cp -R "$GUESTE0/e3p2-1" "$RES/guest-out/" 2>/dev/null
  cp "$GUESTE0/auto.log" "$RES/guest-out/" 2>/dev/null
  echo "guest output copied from $GUESTE0"
else
  echo "guest output folder not found on $DEV"
fi
diskutil unmountDisk "$DEV" > /dev/null 2>&1
hdiutil detach "$DEV" > /dev/null 2>&1

if grep -q "stopped after" "$VMMLOG"; then
  rm -f "$BACKUP" && echo "clean stop, backup removed"
else
  echo "no clean stop line in the VMM log: backup kept at $BACKUP"
fi
echo "done $(date +%FT%T)" >> "$RES/meta.txt"
