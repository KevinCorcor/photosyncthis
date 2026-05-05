#!/usr/bin/env bash

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE"
}

die() {
  log "ERROR: $*"
  echo "ERROR: $*" >&2
  exit 1
}

skip() {
  log "DRY RUN — skipping: $*"
}

is_dry_run() {
  [[ "${DRY_RUN:-0}" == "1" ]]
}

should_clear_source() {
  [[ "${DELETE_AFTER_COPY:-0}" == "1" ]]
}

init_paths() {
  STAMP="$(date +%F_%H-%M-%S)"
  LOG_DIR="${LOG_DIR:-$HOME/.local/state/camera-import}"
  LOG_FILE="$LOG_DIR/copy-$STAMP.log"
  RUN_DIR="$DEST_ROOT/intake-$STAMP"
  SRC_MANIFEST="$LOG_DIR/source-$STAMP.txt"
  DST_MANIFEST="$LOG_DIR/dest-$STAMP.txt"

  mkdir -p "$LOG_DIR"
}

show_plan() {
  log "##########################################"
  log "Source:            $SOURCE_ROOT"
  log "Destination root:  $DEST_ROOT"
  log "Planned intake dir: $RUN_DIR"
  log "Dry run:           ${DRY_RUN:-0}"
  log "Delete after copy: ${DELETE_AFTER_COPY:-0}"
  log "##########################################"
}

beep() {
  paplay /usr/share/sounds/freedesktop/stereo/complete.oga >/dev/null 2>&1 ||
  canberra-gtk-play -i complete >/dev/null 2>&1 ||
  printf '\a' || true
}

eject_source() {
  if is_dry_run; then
    skip "eject: $SOURCE_ROOT"
    return 0
  fi

  local srcdev base
  srcdev=$(findmnt -n -o SOURCE --target "$SOURCE_ROOT" 2>/dev/null) || {
    log "Could not determine device for eject"
    return 0
  }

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
  local bat=""

  if command -v upower >/dev/null 2>&1; then
    bat=$(upower -e | grep -m1 BAT || true)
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

validate_inputs() {
    [[ -n "${SOURCE_ROOT:-}" ]] || die "Usage: $0 <source-mount> <destination-root>"
    [[ -n "${DEST_ROOT:-}" ]]   || die "Usage: $0 <source-mount> <destination-root>"
    [[ -d "$SOURCE_ROOT" ]]     || die "Source path not found: $SOURCE_ROOT"
    [[ -d "$DEST_ROOT" ]] || die "Destination does not exist: $DEST_ROOT"
    [[ -w "$DEST_ROOT" ]] || die "Destination is not writable: $DEST_ROOT"
}

build_manifest() {
  local root="$1"
  local outfile="$2"

  find "$root" -type f -printf '%P|%s\n' | sort > "$outfile"
}

verify_copy() {
  local src="$1"
  local dst="$2"
  local src_manifest="$3"
  local dst_manifest="$4"

  log "Building manifests for verification..."
  build_manifest "$src" "$src_manifest"
  build_manifest "$dst" "$dst_manifest"

  local src_count dst_count src_bytes dst_bytes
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

  VERIFIED_MANIFEST="$LOG_DIR/verified-$STAMP.txt"
  cp "$src_manifest" "$VERIFIED_MANIFEST"

  log "Verification PASSED — all $src_count files accounted for."
  log "Verified manifest written to: $VERIFIED_MANIFEST"
}

clear_source() {
  local src="$1"
  local verified_manifest="$2"
  local dst="$3"

  [[ -f "$verified_manifest" ]] || die "Verified manifest not found: $verified_manifest"

  if is_dry_run; then
    skip "clear source from verified manifest: $src"
    return 0
  fi

  local file_count
  file_count=$(wc -l < "$verified_manifest" | tr -d ' ')

  echo
  echo "Verified backup exists at:"
  echo "  $dst"
  echo
  echo "This step will delete ONLY the $file_count verified files listed in:"
  echo "  $verified_manifest"
  echo
  echo "It will NOT do a blanket delete of the source."
  echo

  read -r -p "Type DELETE to remove only verified files from the source: " confirm
  [[ "$confirm" == "DELETE" ]] || {
    log "Deletion cancelled by user"
    exit 3
  }

  log "Deleting only verified files from source..."

  local relpath fullpath deleted_count missing_count failed_count
  deleted_count=0
  missing_count=0
  failed_count=0

  while IFS='|' read -r relpath _size; do
    [[ -n "$relpath" ]] || continue
    fullpath="$src/$relpath"

    if [[ -f "$fullpath" ]]; then
      if rm -- "$fullpath"; then
        log "Deleted: $relpath"
        ((deleted_count+=1))
      else
        log "FAILED to delete: $relpath"
        ((failed_count+=1))
      fi
    else
      log "Already missing, skipped: $relpath"
      ((missing_count+=1))
    fi
  done < "$verified_manifest"

  if (( failed_count > 0 )); then
    die "One or more verified files could not be deleted. Aborting."
  fi

  find "$src" -mindepth 1 -depth -type d -empty -delete 2>/dev/null || true

  log "Verified file deletion complete."
  log "Deleted: $deleted_count, already missing: $missing_count, failed: $failed_count"
}

run_copy() {
  local rsync_flags=(-avh --no-owner --no-group --prune-empty-dirs)

  if is_dry_run; then
    log "Dry run — no files or folders will be created or modified."
    rsync_flags+=(-n)
    rsync "${rsync_flags[@]}" "$SOURCE_ROOT/" "$RUN_DIR/"
    log "Dry run complete — nothing copied."
    return 0
  fi

  mkdir -p "$RUN_DIR"
  log "Created intake folder: $RUN_DIR"

  rsync "${rsync_flags[@]}" "$SOURCE_ROOT/" "$RUN_DIR/"
  log "Copy step complete."
}

finish_run() {
  sync || true
  # not sure we want to auto do this
  #eject_source
  beep
  log "Done. Intake folder: $RUN_DIR"
}

main() {
  SOURCE_ROOT="${1:-}"
  DEST_ROOT="${2:-}"
  DELETE_AFTER_COPY="${DELETE_AFTER_COPY:-0}"
  DRY_RUN="${DRY_RUN:-1}"
  LOG_DIR="${LOG_DIR:-$HOME/.local/state/camera-import}"
  MIN_BATTERY="${MIN_BATTERY:-15}"

  init_paths
  validate_inputs
  check_battery
  show_plan
  run_copy

  if is_dry_run; then
    skip "verify copy: $SOURCE_ROOT vs $RUN_DIR"
    skip "clear source: $SOURCE_ROOT"
    skip "eject: $SOURCE_ROOT"
    return 0
  fi

  verify_copy "$SOURCE_ROOT" "$RUN_DIR" "$SRC_MANIFEST" "$DST_MANIFEST"

  if should_clear_source; then
    clear_source "$SOURCE_ROOT" "$VERIFIED_MANIFEST" "$RUN_DIR"
  fi

  finish_run
}