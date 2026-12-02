#!/usr/bin/env bash
#
# Reproduce the unprivileged runsc path on the host, without an emulator.
#
# Every remaining wall is a *capability* wall: uid != 0, CapEff 0. That reproduces on
# a normal Linux host by dropping to an unprivileged user, so the loop is seconds
# instead of a 10-minute bazel build plus a 7-minute emulator boot.
#
# Does NOT reproduce on the host (still needs a device): SELinux denials, and a
# kernel without CONFIG_USER_NS.
#
# Usage:
#   tools/debug-unprivileged.sh [--build] [--keep] [--user NAME] [--extra ARG]...
#
#   --build   rebuild runsc + gvisor_sentry first (the slow step)
#   --keep    leave the work tree for inspection
#   --user    unprivileged user to run as (default: nobody)
#   --extra   extra runsc flag, repeatable
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO/bazel-bin/runsc/runsc_/runsc"
SENTRY="$REPO/bazel-bin/runsc/cmd/sentry/gvisor_sentry_/gvisor_sentry"
WORK="${WORK:-/tmp/runsc-unpriv}"
# root:memory keeps lisafs and needs no host mount; none forces 9p over an fd.
OVERLAY2="${OVERLAY2:-none}"
USER_NAME="nobody"
DO_BUILD=0
KEEP=0
DEVICE=0
EXTRA=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build) DO_BUILD=1; shift ;;
    --keep)  KEEP=1; shift ;;
    --user)  USER_NAME="$2"; shift 2 ;;
    --extra) EXTRA+=("$2"); shift 2 ;;
    --device) DEVICE=1; shift ;;
    --help|-h) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

log() { printf '\n=== %s\n' "$*"; }

if [[ "$DEVICE" == 1 ]]; then
  # Run the same thing on an attached device, inside the app's data dir: that is the
  # only place an app may create the control socket (app_data_file; shell_data_file
  # is denied by SELinux).
  ADB="${ADB:-adb}"
  PKG="${PKG:-com.vyzorix.agent}"
  log "device mode: staging into /data/user/0/$PKG/files/rt"
  TMP="$(mktemp -d)"
  cp "$BIN" "$TMP/runsc"
  cp "$SENTRY" "$TMP/gvisor_sentry"
  for pair in \
    "$REPO/bazel-bin/runsc/prewarmer/gvisor-sentry-prewarmer:gvisor-sentry-prewarmer" \
    "$REPO/bazel-bin/runsc/fdparking/runsc-fd-parking:runsc-fd-parking" \
    "$REPO/bazel-bin/runsc/procumounter/gvisor-proc-umounter:gvisor-proc-umounter" ; do
    src="${pair%%:*}"; name="${pair##*:}"
    [[ -f "$src" ]] && cp "$src" "$TMP/$name"
  done
  # Build the spec on the host: a shell printf through sed mangles the quotes.
  python3 - "$TMP/config.json" "/data/user/0/$PKG/files/rt/bundle/rootfs" <<'PY'
import json, sys
spec = {
    "ociVersion": "1.0.2",
    "process": {
        "terminal": False,
        "user": {"uid": 0, "gid": 0},
        "args": ["/bin/sh", "-c", "echo sandbox-ok"],
        "env": ["PATH=/system/bin:/bin"],
        "cwd": "/",
    },
    "root": {"path": sys.argv[2], "readonly": False},
    "hostname": "unpriv",
    "mounts": [
        {"destination": "/proc", "type": "proc", "source": "proc"},
        {"destination": "/dev", "type": "tmpfs", "source": "tmpfs", "options": ["nosuid", "mode=755"]},
    ],
    "linux": {"namespaces": [{"type": "mount"}, {"type": "ipc"}, {"type": "uts"}]},
}
json.dump(spec, open(sys.argv[1], "w"), indent=2)
PY
  "$ADB" shell rm -rf /data/local/tmp/rt-stage >/dev/null 2>&1
  # `push DIR DEST` creates DEST/DIR; pushing "." puts the files directly in DEST.
  "$ADB" push "$TMP/." /data/local/tmp/rt-stage >/dev/null || exit 1
  "$ADB" shell "run-as $PKG sh -c 'rm -rf files/rt ; mkdir -p files/rt/gvisor-bin files/rt/state files/rt/bundle/rootfs ; cp /data/local/tmp/rt-stage/* files/rt/ ; mv files/rt/gvisor_sentry files/rt/gvisor-bin/ 2>/dev/null; for f in gvisor-sentry-prewarmer runsc-fd-parking gvisor-proc-umounter; do mv files/rt/\$f files/rt/gvisor-bin/ 2>/dev/null; done ; chmod 755 files/rt/runsc files/rt/gvisor-bin/* ; cp files/rt/config.json files/rt/bundle/config.json'"
  log "running on device as the app"
  "$ADB" shell "run-as $PKG sh -c 'cd files/rt && timeout 150 ./runsc --TESTONLY-unsafe-nonroot --overlay2=${OVERLAY2:-none} --platform=ptrace --network=host --ignore-cgroups ${EXTRA[*]:-} --debug --debug-log=\$PWD/dbg.log --panic-log=\$PWD/panic.log --root=\$PWD/state run --bundle=\$PWD/bundle dbg > \$PWD/out.txt 2>&1; echo EXIT=\$?; tail -4 \$PWD/out.txt; echo --- fatal:; grep -m1 -E \"FATAL ERROR|panic:\" dbg.log'"
  rm -rf "$TMP"
  exit 0
fi



if [[ "$DO_BUILD" == 1 ]]; then
  log "building runsc + gvisor_sentry"
  ( cd "$REPO" && PATH=/workspace/go/bin:$PATH GOFLAGS=-buildvcs=false \
      make build TARGETS="runsc //runsc/cmd/sentry:gvisor_sentry" ) || exit 1
fi

[[ -x "$BIN" ]] || { echo "no runsc at $BIN (use --build)" >&2; exit 1; }
[[ -f "$SENTRY" ]] || { echo "no gvisor_sentry at $SENTRY (use --build)" >&2; exit 1; }

log "staging in $WORK as $USER_NAME"
sudo rm -rf "$WORK"
sudo mkdir -p "$WORK/rt/gvisor-bin" "$WORK/rt/state" "$WORK/rt/bundle/rootfs"
sudo cp "$BIN" "$WORK/rt/runsc"
sudo cp "$SENTRY" "$WORK/rt/gvisor-bin/gvisor_sentry"
# The other sidecars: runsc refuses to start without the prewarmer, and the
# fd-parking / proc-umounter helpers are tiny static binaries.
for pair in   "$REPO/bazel-bin/runsc/prewarmer/gvisor-sentry-prewarmer:gvisor-sentry-prewarmer"   "$REPO/bazel-bin/runsc/fdparking/runsc-fd-parking:runsc-fd-parking"   "$REPO/bazel-bin/runsc/procumounter/gvisor-proc-umounter:gvisor-proc-umounter" ; do
  src="${pair%%:*}"; name="${pair##*:}"
  [[ -f "$src" ]] && sudo cp "$src" "$WORK/rt/gvisor-bin/$name"
done
sudo cp "$BIN" "$WORK/rt/bundle/rootfs/runsc"
sudo chmod 755 "$WORK/rt/runsc" "$WORK/rt/gvisor-bin/gvisor_sentry" \
               "$WORK/rt/bundle/rootfs/runsc"
sudo chown -R "$USER_NAME" "$WORK"

cat > /tmp/runsc-unpriv-config.json <<JSON
{
  "ociVersion": "1.0.2",
  "process": {
    "terminal": false,
    "user": {"uid": 0, "gid": 0},
    "args": ["/bin/sh", "-c", "echo sandbox-ok"],
    "env": ["PATH=/"],
    "cwd": "/"
  },
  "root": {"path": "$WORK/rt/bundle/rootfs", "readonly": false},
  "hostname": "unpriv",
  "mounts": [
    {"destination": "/proc", "type": "proc", "source": "proc"},
    {"destination": "/dev", "type": "tmpfs", "source": "tmpfs", "options": ["nosuid", "mode=755"]}
  ],
  "linux": {"namespaces": [{"type": "mount"}, {"type": "ipc"}, {"type": "uts"}]}
}
JSON
sudo cp /tmp/runsc-unpriv-config.json "$WORK/rt/bundle/config.json"
sudo chown "$USER_NAME" "$WORK/rt/bundle/config.json"

log "running as $USER_NAME (uid != 0, no capabilities)"
OUT="$WORK/out.txt"
sudo -u "$USER_NAME" sh -c "cd '$WORK/rt' && \
  '$WORK/rt/runsc' --TESTONLY-unsafe-nonroot --overlay2=${OVERLAY2:-none} \
    --platform=ptrace --network=host --ignore-cgroups \
    ${EXTRA[*]:-} \
    --debug --debug-log='$WORK/rt/dbg.log' \
    --root='$WORK/rt/state' run --bundle='$WORK/rt/bundle' dbg \
    > '$OUT' 2>&1"
rc=$?

log "exit=$rc"
echo "--- stdout/stderr:"
tail -6 "$OUT" 2>/dev/null
echo "--- first fatal:"
grep -m1 -E "FATAL ERROR|panic:" "$WORK/rt/dbg.log" 2>/dev/null || echo "(none)"
echo "--- last log lines:"
tail -3 "$WORK/rt/dbg.log" 2>/dev/null

if [[ "$KEEP" == 1 ]]; then
  log "kept $WORK"
else
  sudo rm -rf "$WORK"
fi

exit "$rc"
