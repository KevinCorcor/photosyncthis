#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_ROOT="${1:-}"
DEST_ROOT="${2:-}"
NFS_EXPORT="${NFS_EXPORT:-}"
DELETE_AFTER_COPY="${DELETE_AFTER_COPY:-0}"
DRY_RUN="${DRY_RUN:-1}"
LOG_DIR="${LOG_DIR:-$HOME/.local/state/camera-import}"
MIN_BATTERY="${MIN_BATTERY:-15}"

mkdir -p "$LOG_DIR"
STAMP="$(date +%F_%H-%M-%S)"
LOG_FILE="$LOG_DIR/copy-$STAMP.log"
RUN_DIR="$DEST_ROOT/intake-$STAMP"
SRC_MANIFEST="$LOG_DIR/source-$STAMP.txt"
DST_MANIFEST="$LOG_DIR/dest-$STAMP.txt"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; echo "ERROR: $*" >&2; exit 1; }
skip() { log "DRY RUN — skipping: $*"; }

beep() {
  paplay /usr/share/sounds/freedesktop/stereo/complete.oga >/dev/null 2>&1 ||
  canberra-gtk-play -i complete >/dev/null 2>&1 ||
  printf '\a' || true
}

eject_source() {
  if [[ "$DRY_RUN" == "1" ]]; then 
    skip "eject: $SOURCE_ROOT"; 
    return;
  fi

  local srcdev base
  srcdev=$(findmnt -n -o SOURCE --target "$SOURCE_ROOT" 2>/dev/null) || { log "Could not determine device for eject"; return; }
  log "Syncing and unmounting $SOURCE_ROOT ($srcdev)"
  sync || true
  umount "$SOURCE_ROOT" || true
  base="${srcdev%%[0-9]*}"
  udisksctl power-off -b "$base" >/dev/null 2>&1 ||
  eject "$base" >/dev/null 2>&1 || true
  log "Ejected $base"
}

check_battery() {
  local pct=""
  if command -v upower >/dev/null 2>&1; then
    local bat; bat=$(upower -e | grep -m1 BAT || true)
    [[ -n "$bat" ]] && pct=$(upower -i "$bat" | awk -F': *' '/percentage/{gsub(/%/,"",$2);print $2;exit}')
  elif [[ -r /sys/class/power_supply/BAT0/capacity ]]; then
    pct=$(cat /sys/class/power_supply/BAT0/capacity)
  fi
  if [[ -n "$pct" && "$pct" =~ ^[0-9]+$ ]]; then
    (( pct < MIN_BATTERY )) && die "Battery at ${pct}% — minimum is ${MIN_BATTERY}%. Refusing to start."
    log "Battery OK: ${pct}%"
  else
    log "Battery status unavailable — continuing"
  fi
}

check_destination() {
  [[ -d "$DEST_ROOT" ]]  || die "Destination does not exist: $DEST_ROOT"
  [[ -w "$DEST_ROOT" ]]  || die "Destination is not writable: $DEST_ROOT"

  if [[ -n "$NFS_EXPORT" ]]; then
    mount | grep -F " on $DEST_ROOT " | grep -qF "$NFS_EXPORT" || \
      die "Expected NFS export $NFS_EXPORT is not mounted on $DEST_ROOT"
    log "NFS destination verified: $NFS_EXPORT"
  fi

  log "Destination OK: $DEST_ROOT"
}

build_manifest() {
  local root="$1" outfile="$2"
  find "$root" -type f -printf '%P|%s\n' | sort > "$outfile"
}

# Builds manifests for source and destination, diffs them, and reports any
# missing files. Returns 0 if verified, exits 2 if verification fails.
verify_copy() {
  local src="$1" dst="$2" src_manifest="$3" dst_manifest="$4"

  log "Building manifests for verification..."
  build_manifest "$src" "$src_manifest"
  build_manifest "$dst" "$dst_manifest"

  local src_count src_bytes dst_count dst_bytes
  src_count=$(wc -l < "$src_manifest" | tr -d ' ')
  dst_count=$(wc -l < "$dst_manifest" | tr -d ' ')
  src_bytes=$(awk -F'|' '{s+=$2} END{print s+0}' "$src_manifest")
  dst_bytes=$(awk -F'|' '{s+=$2} END{print s+0}' "$dst_manifest")

  log "Source:      $src_count files / $src_bytes bytes"
  log "Destination: $dst_count files / $dst_bytes bytes"

  if ! diff -u "$src_manifest" "$dst_manifest" >> "$LOG_FILE" 2>&1; then
    echo
    echo "Verification FAILED — source and destination do not match."
    echo "Missing or mismatched files:"
    comm -23 <(cut -d'|' -f1 "$src_manifest") <(cut -d'|' -f1 "$dst_manifest") | sed 's/^/  /'
    echo
    echo "Deletion blocked. Review log: $LOG_FILE" >&2
    exit 2
  fi

  log "Verification PASSED — all $src_count files accounted for."
}

clear_source() {
  if [[ "$DRY_RUN" == "1" ]]; then skip "clear source: $SOURCE_ROOT"; return; fi

  local src="$1" src_manifest="$2" dst="$3"
  echo
  echo "All $(wc -l < "$src_manifest" | tr -d ' ') files verified at:"
  echo "  $dst"
  echo
  read -r -p "Type DELETE to clear the source: " confirm
  [[ "$confirm" == "DELETE" ]] || { log "Deletion cancelled by user"; exit 3; }

  log "Clearing source files..."
  find "$src" -type f -delete
  find "$src" -mindepth 1 -depth -type d -empty -delete 2>/dev/null || true
  log "source cleared."
}

run_copy() {
  if [[ "$DRY_RUN" == "1" ]]; then
    log "Dry run — No files or folders will be created or modified."
  fi

  [[ "$DRY_RUN" == "0" ]] && mkdir -p "$RUN_DIR"

  RSYNC_FLAGS=(-avh --no-owner --no-group --prune-empty-dirs)
  [[ "$DRY_RUN" == "1" ]] && RSYNC_FLAGS+=(-n)

  rsync "${RSYNC_FLAGS[@]}" "$SOURCE_ROOT/" "$RUN_DIR/" 
  #| tee -a "$LOG_FILE"

  [[ "$DRY_RUN" == "1" ]] && { log "Dry run complete — nothing copied."; }
}

# ── Guards ────────────────────────────────────────────────────────────────────

[[ -z "$SOURCE_ROOT" ]] && die "Usage: $0 <source-mount> <destination-root>"
[[ -z "$DEST_ROOT"   ]] && die "Usage: $0 <source-mount> <destination-root>"
[[ -d "$SOURCE_ROOT" ]] || die "Source path not found: $SOURCE_ROOT"

# ── Pre-flight ────────────────────────────────────────────────────────────────

check_battery
check_destination

log "##########################################"

log "Source:           $SOURCE_ROOT"
log "Destination:      $RUN_DIR"
log "Dry run:          $DRY_RUN"
log "Delete after copy: $DELETE_AFTER_COPY"

log "##########################################"

# ── Copy ──────────────────────────────────────────────────────────────────────

run_copy

# ── Verify ────────────────────────────────────────────────────────────────────

verify_copy "$SOURCE_ROOT" "$RUN_DIR" "$SRC_MANIFEST" "$DST_MANIFEST"

# ── Clear ─────────────────────────────────────────────────────────────────────

[[ "$DELETE_AFTER_COPY" == "1" ]] && clear_source "$SOURCE_ROOT" "$SRC_MANIFEST" "$RUN_DIR"

# ── Finish ────────────────────────────────────────────────────────────────────

sync || true
eject_source
beep
log "Done. Intake folder: $RUN_DIR"