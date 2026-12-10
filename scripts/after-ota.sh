#!/data/data/com.termux/files/usr/bin/env bash
#
# Run this on the device (Termux) after a LineageOS OTA has booted.
# It re-creates the namespace-enabled kernel for the new ROM, verifies it
# against the ROM's vendor modules, repacks boot.img and (optionally) flashes it.
#
# Usage:
#   scripts/after-ota.sh                # prepare + cloud build + verify + repack, no flash
#   scripts/after-ota.sh --flash        # ... and write boot_<slot>
#   scripts/after-ota.sh --upload       # also upload stock/new boot to $FTP_URL
#   scripts/after-ota.sh --prepare-only # only refresh config + build.env and push
#
# Environment:
#   SU          su command for local root (default su, e.g. KernelSU/Magisk)
#   MAGISKBOOT  path to magiskboot (default ~/.local/bin/magiskboot)
#   FTP_URL     e.g. ftp://10.85.241.141:2121/erhai-kernel-backup (for --upload)
#
set -euo pipefail

REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO_DIR"

SU=${SU:-su}
GH=${GH:-gh}
MAGISKBOOT=${MAGISKBOOT:-$HOME/.local/bin/magiskboot}
BACKUP_ROOT=${BACKUP_ROOT:-$HOME/archive/erhai-kernel-backup}

# Run a command locally as root. Pass the command as one shell string.
dev() { "$SU" -c "$*"; }

DO_FLASH=0
DO_UPLOAD=0
PREPARE_ONLY=0
USE_RUN_ID=""
while [ $# -gt 0 ]; do
  case "$1" in
    --flash) DO_FLASH=1 ;;
    --upload) DO_UPLOAD=1 ;;
    --prepare-only) PREPARE_ONLY=1 ;;
    --run-id) shift; USE_RUN_ID=${1:-}; [ -n "$USE_RUN_ID" ] || { echo "--run-id needs an id" >&2; exit 2; } ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ -f build.env ] || die "run from the erhai-ns-build repo"
# shellcheck disable=SC1091
set -a; . ./build.env; set +a

command -v "$SU" >/dev/null || die "su not found"
command -v "$GH" >/dev/null || die "gh not found"
command -v python3 >/dev/null || die "python3 not found"
[ -x "$MAGISKBOOT" ] || die "magiskboot not found: $MAGISKBOOT (set MAGISKBOOT=...)"

[ "$(dev id -u)" = "0" ] || die "su is not available (root denied)"

UNAME=$(dev uname -r)
BUILD_UTC=$(dev getprop ro.build.date.utc)
BUILD_DATE=$(dev getprop ro.build.date)
BRANCH=lineage-$(dev getprop ro.lineage.build.version)
SLOT=$(dev getprop ro.boot.slot_suffix)
FINGERPRINT=$(dev getprop ro.build.fingerprint)
BOOT_PART="boot${SLOT}"

[ -n "$UNAME" ] && [ -n "$BUILD_UTC" ] && [ -n "$BRANCH" ] || die "failed to read device properties"

eval "$(python3 - "$UNAME" <<'PY'
import re, shlex, sys
rel = sys.argv[1]
m = re.match(r'^(\d+\.\d+\.\d+)(-.+)$', rel)
if not m:
    sys.exit(f'cannot parse kernel release: {rel}')
ver, local = m.group(1), m.group(2)
c = re.search(r'-g([0-9a-f]{7,40})', rel)
if not c:
    sys.exit(f'cannot find kernel commit in: {rel}')
print(f'KERNEL_VER={shlex.quote(ver)}')
print(f'LOCALVERSION={shlex.quote(local)}')
print(f'KERNEL_SHA={shlex.quote(c.group(1))}')
print(f'EXPECTED_RELEASE={shlex.quote(ver + local)}')
PY
)"

KERNEL_SHA=$("$GH" api "repos/${KERNEL_REPO}/commits/${KERNEL_SHA}" --jq .sha)
UNTIL=$(python3 -c "import datetime,sys;print(datetime.datetime.utcfromtimestamp(int(sys.argv[1])).strftime('%Y-%m-%dT%H:%M:%SZ'))" "$BUILD_UTC")
MODULES_SHA=$("$GH" api "repos/${MODULES_REPO}/commits?sha=${BRANCH}&until=${UNTIL}&per_page=1" --jq '.[0].sha')
DEVICETREES_SHA=$("$GH" api "repos/${DEVICETREES_REPO}/commits?sha=${BRANCH}&until=${UNTIL}&per_page=1" --jq '.[0].sha')
[ -n "$MODULES_SHA" ] && [ -n "$DEVICETREES_SHA" ] || die "failed to resolve modules/devicetrees revisions"

WORKDIR="$BACKUP_ROOT/after-ota-${EXPECTED_RELEASE}-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$WORKDIR"
log "device:   $FINGERPRINT"
log "kernel:   $UNAME (commit $KERNEL_SHA, slot $SLOT)"
log "build:    $BUILD_DATE ($BUILD_UTC)"
log "revisions: modules=$MODULES_SHA devicetrees=$DEVICETREES_SHA"
log "workdir:  $WORKDIR"

log "reading stock kernel config"
dev "cat /proc/config.gz" > "$WORKDIR/config.gz"
zcat "$WORKDIR/config.gz" > "$WORKDIR/stock.config"

log "applying namespace deltas to config"
python3 - "$WORKDIR/stock.config" "$REPO_DIR/config/erhai.config" "$LOCALVERSION" <<'PY'
import re, sys
src, dst, localversion = sys.argv[1], sys.argv[2], sys.argv[3]
want = {
    "CONFIG_LOCALVERSION": '"%s"' % localversion,
    "CONFIG_LOCALVERSION_AUTO": None,
    "CONFIG_SYSVIPC": "y",
    "CONFIG_POSIX_MQUEUE": "y",
    "CONFIG_IPC_NS": "y",
    "CONFIG_PID_NS": "y",
    "CONFIG_USER_NS": "y",
    "CONFIG_DEVTMPFS": "y",
    "CONFIG_TMPFS_XATTR": "y",
    "CONFIG_TMPFS_POSIX_ACL": "y",
    "CONFIG_CFS_BANDWIDTH": "y",
    "CONFIG_CGROUP_PIDS": "y",
    "CONFIG_MACVLAN": "y",
    "CONFIG_IP6_NF_NAT": "y",
    "CONFIG_IP6_NF_TARGET_MASQUERADE": "y",
}
lines = open(src).read().splitlines()
out, seen = [], set()
for ln in lines:
    m = re.match(r'^(?:# )?(CONFIG_[A-Z0-9_]+)(?: is not set|=.*)$', ln)
    if m and m.group(1) in want:
        k = m.group(1); v = want[k]; seen.add(k)
        out.append(f"# {k} is not set" if v is None else f"{k}={v}")
    else:
        out.append(ln)
for k, v in want.items():
    if k not in seen:
        out.append(f"# {k} is not set" if v is None else f"{k}={v}")
open(dst, "w").write("\n".join(out) + "\n")
PY

log "updating build.env"
python3 - "$REPO_DIR/build.env" "$BRANCH" "$KERNEL_SHA" "$MODULES_SHA" "$DEVICETREES_SHA" "$EXPECTED_RELEASE" <<'PY'
import sys
path, branch, ksha, msha, dsha, rel = sys.argv[1:]
vals = {
    "LINEAGE_BRANCH": branch,
    "KERNEL_SHA": ksha,
    "MODULES_SHA": msha,
    "DEVICETREES_SHA": dsha,
    "EXPECTED_RELEASE": rel,
}
out = []
for ln in open(path).read().splitlines():
    k = ln.split("=", 1)[0]
    out.append(f"{k}={vals[k]}" if k in vals else ln)
open(path, "w").write("\n".join(out) + "\n")
PY

git diff --stat -- build.env config/erhai.config || true
if [ "$PREPARE_ONLY" = 1 ]; then
  log "prepare-only: files updated; not committing or building"
  exit 0
fi

REPO_SLUG=$("$GH" repo view --json nameWithOwner -q .nameWithOwner)
if [ -n "$USE_RUN_ID" ]; then
  RUN_ID=$USE_RUN_ID
  log "using existing run $RUN_ID"
  STATUS=$("$GH" run view "$RUN_ID" -R "$REPO_SLUG" --json status,conclusion --jq '.status+" "+(.conclusion//"")')
  case "$STATUS" in
    "completed success") ;;
    completed*) die "run $RUN_ID did not succeed: $STATUS" ;;
    *) log "run is $STATUS; waiting"; "$GH" run watch "$RUN_ID" -R "$REPO_SLUG" --exit-status --interval 30 \
         || die "cloud build failed: run $RUN_ID" ;;
  esac
else
  if ! git diff --quiet -- build.env config/erhai.config; then
    log "committing and pushing build inputs"
    git add build.env config/erhai.config
    git -c user.name="${GIT_AUTHOR_NAME:-$(git config user.name || echo minjeg)}" \
        -c user.email="${GIT_AUTHOR_EMAIL:-$(git config user.email || echo minjeg@users.noreply.github.com)}" \
        commit -q -m "kernel: update for $EXPECTED_RELEASE"
    git push -q
  else
    log "build inputs unchanged; rebuilding anyway"
  fi

  log "triggering cloud build"
  "$GH" workflow run build.yml -R "$REPO_SLUG"
  RUN_ID=""
  for _ in $(seq 1 20); do
    sleep 5
    RUN_ID=$("$GH" run list -R "$REPO_SLUG" --workflow=build.yml --limit 1 --json databaseId --jq '.[0].databaseId')
    [ -n "$RUN_ID" ] && break
  done
  [ -n "$RUN_ID" ] || die "could not find triggered workflow run"
  log "watching run $RUN_ID"
  "$GH" run watch "$RUN_ID" -R "$REPO_SLUG" --exit-status --interval 30 \
    || die "cloud build failed: run $RUN_ID (gh run view $RUN_ID -R $REPO_SLUG --log-failed)"
fi

ART="$WORKDIR/artifact"
log "downloading artifact"
"$GH" run download "$RUN_ID" -R "$REPO_SLUG" -n erhai-kernel-ns -D "$ART" >/dev/null
IMAGE="$ART/arch/arm64/boot/Image"
[ -f "$IMAGE" ] || die "artifact missing Image"

log "checking kernel release"
NEW_REL=$(strings -a "$IMAGE" | sed -n 's/^Linux version \([^ ]*\).*/\1/p' | head -1)
[ "$NEW_REL" = "$EXPECTED_RELEASE" ] || die "release mismatch: got $NEW_REL want $EXPECTED_RELEASE"

log "copying vendor_dlkm modules and checking CRC/ABI"
rm -rf "$WORKDIR/vendor_modules"
mkdir -p "$WORKDIR/vendor_modules"
dev "cp -a /vendor_dlkm/lib/modules/. '$WORKDIR/vendor_modules/'"
dev "chown -R $(id -u):$(id -g) '$WORKDIR/vendor_modules'"
python3 tools/verify_crc.py \
  --symvers "$ART/Module.symvers" \
  --modules "$WORKDIR/vendor_modules"

log "backing up current boot${SLOT}"
dev "dd if=/dev/block/by-name/${BOOT_PART} of='$WORKDIR/boot_stock.img' bs=4M" >/dev/null 2>&1
[ -f "$WORKDIR/boot_stock.img" ] || die "failed to back up boot${SLOT}"

log "repacking boot image"
REPACK="$WORKDIR/repack"
mkdir -p "$REPACK"
cd "$REPACK"
cp "$WORKDIR/boot_stock.img" orig.img
"$MAGISKBOOT" unpack -h orig.img >/dev/null
cp "$IMAGE" kernel
"$MAGISKBOOT" repack orig.img new_boot.img >/dev/null
"$MAGISKBOOT" unpack -h new_boot.img >/dev/null 2>&1 || die "repacked image is not parseable"
cmp -s kernel "$IMAGE" || die "repacked kernel does not match"
NEW_SHA=$(sha256sum new_boot.img | cut -d' ' -f1)
STOCK_SHA=$(sha256sum "$WORKDIR/boot_stock.img" | cut -d' ' -f1)
log "new_boot:  $REPACK/new_boot.img  sha256=$NEW_SHA"
log "stock:     $WORKDIR/boot_stock.img  sha256=$STOCK_SHA"

if [ "$DO_UPLOAD" = 1 ]; then
  [ -n "${FTP_URL:-}" ] || die "--upload needs FTP_URL (e.g. ftp://10.85.241.141:2121/erhai-kernel-backup)"
  log "uploading backups to $FTP_URL"
  for f in new_boot.img orig.img; do
    curl -sS --ftp-create-dirs -T "$REPACK/$f" "$FTP_URL/${EXPECTED_RELEASE}-$(date -u +%Y%m%d)-$f"
  done
  printf 'kernel=%s\nstock_sha256=%s\nnew_sha256=%s\n' "$EXPECTED_RELEASE" "$STOCK_SHA" "$NEW_SHA" \
    > "$WORKDIR/sha256.txt"
  curl -sS --ftp-create-dirs -T "$WORKDIR/sha256.txt" "$FTP_URL/${EXPECTED_RELEASE}-$(date -u +%Y%m%d)-sha256.txt"
fi

if [ "$DO_FLASH" = 1 ]; then
  log "flashing ${BOOT_PART}"
  NOW_SHA=$(sha256sum "$REPACK/new_boot.img" | cut -d' ' -f1)
  [ "$NOW_SHA" = "$NEW_SHA" ] || die "local image hash changed: $NOW_SHA != $NEW_SHA"
  dev "dd if='$REPACK/new_boot.img' of=/dev/block/by-name/${BOOT_PART} bs=4M conv=fsync" >/dev/null 2>&1
  dev sync
  GOT=$(dev "sha256sum /dev/block/by-name/${BOOT_PART}" | awk '{print $1}')
  [ "$GOT" = "$NEW_SHA" ] || die "readback hash mismatch: $GOT != $NEW_SHA"
  log "flash verified. Reboot manually (reboot will kill this Termux session)."
  log "rollback: dev \"dd if='$WORKDIR/boot_stock.img' of=/dev/block/by-name/${BOOT_PART} bs=4M conv=fsync && sync && reboot\""
else
  log "not flashing (add --flash). Verified image: $REPACK/new_boot.img"
fi
