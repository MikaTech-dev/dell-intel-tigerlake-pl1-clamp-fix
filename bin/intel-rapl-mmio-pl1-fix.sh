#!/usr/bin/env bash
# Apply and verify the Intel RAPL MMIO package power limit; retries and records status.
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mikatech-dev

set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ -r "$SCRIPT_DIR/intel-rapl-mmio-pl1-common.sh" ]; then
  # shellcheck source=bin/intel-rapl-mmio-pl1-common.sh
  . "$SCRIPT_DIR/intel-rapl-mmio-pl1-common.sh"
elif [ -r "$SCRIPT_DIR/../lib/intel-rapl-mmio-pl1/common.sh" ]; then
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/../lib/intel-rapl-mmio-pl1/common.sh"
elif [ -r "$SCRIPT_DIR/../lib/common.sh" ]; then
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/../lib/common.sh"
else
  echo "intel-rapl-mmio-pl1-fix: common helper not found" >&2
  exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "intel-rapl-mmio-pl1-fix: must be run as root" >&2
  exit 1
fi

CONF=$(pl1_resolve_config "$SCRIPT_DIR")
pl1_load_config "$CONF" || exit 1

LIMIT_FILE=$CPU_PL1_FILE
STATUS_FILE=$CPU_PL1_STATUS_FILE
BOOT_CAPTURE_MARKER=${CPU_PL1_BOOT_MARKER:-${STATUS_FILE}.boot-captured}
LIMIT_UW=$((CPU_PL1_WATTS * 1000000))

log() {
  printf '%s [intel-rapl-mmio-pl1-fix] %s\n' "$(date +%T)" "$*"
}

write_status() {
  if ! pl1_write_status "$1" "$STATUS_FILE"; then
    log "failed to write status file: $STATUS_FILE"
  fi
}

if [ "$CPU_PL1_ENABLED" != 1 ]; then
  live=$(pl1_read_live) || live=""
  log "disabled; limit untouched"
  write_status "DISABLED time=$(date -Is) value=$(pl1_fmt_watts "$live")"
  exit 0
fi

last_reason="unknown"
capture_checked=0

for attempt in $(seq 1 "$CPU_PL1_ATTEMPTS"); do
  if [ ! -r "$LIMIT_FILE" ] || [ ! -w "$LIMIT_FILE" ]; then
    last_reason="missing_or_unwritable:$LIMIT_FILE"
    log "attempt $attempt/$CPU_PL1_ATTEMPTS: $last_reason"
    sleep "$CPU_PL1_RETRY_DELAY"
    continue
  fi

  before=$(cat -- "$LIMIT_FILE" 2>/dev/null) || before=""

  if [ "$CPU_PL1_SAVE_ORIGINAL" = 1 ] && [ "$capture_checked" -eq 0 ]; then
    capture_checked=1
    if [ ! -e "$BOOT_CAPTURE_MARKER" ] && pl1_is_uint "$before" && [ "$before" -gt 0 ]; then
      if pl1_capture_original "$before" 1; then
        mkdir -m 0755 -p -- "${BOOT_CAPTURE_MARKER%/*}" 2>/dev/null || true
        : >"$BOOT_CAPTURE_MARKER" 2>/dev/null || true
        log "attempt $attempt/$CPU_PL1_ATTEMPTS: saved original limit $(pl1_fmt_watts_ui "$before")"
      else
        log "attempt $attempt/$CPU_PL1_ATTEMPTS: failed to save original limit"
      fi
    fi
  fi

  if [ "$before" = "$LIMIT_UW" ]; then
    log "attempt $attempt/$CPU_PL1_ATTEMPTS: already ${CPU_PL1_WATTS}W"
    write_status \
      "OK time=$(date -Is) value=$(pl1_fmt_watts "$before") changed=0 attempts=$attempt"
    exit 0
  fi

  err=$(printf '%s\n' "$LIMIT_UW" >"$LIMIT_FILE" 2>&1)
  if [ -n "$err" ]; then
    last_reason="write_failed:${err//$'\n'/ }"
    log "attempt $attempt/$CPU_PL1_ATTEMPTS: $last_reason"
    sleep "$CPU_PL1_RETRY_DELAY"
    continue
  fi

  sleep "$CPU_PL1_VERIFY_DELAY"
  after=$(cat -- "$LIMIT_FILE" 2>/dev/null) || after=""
  if [ "$after" = "$LIMIT_UW" ]; then
    log "attempt $attempt/$CPU_PL1_ATTEMPTS: $(pl1_fmt_watts "$before") -> $(pl1_fmt_watts "$after")"
    write_status \
      "OK time=$(date -Is) old=$(pl1_fmt_watts "$before") value=$(pl1_fmt_watts "$after") changed=1 attempts=$attempt"
    exit 0
  fi

  last_reason="readback_mismatch:got=$(pl1_fmt_watts "${after:-}"):wanted=${CPU_PL1_WATTS}W"
  log "attempt $attempt/$CPU_PL1_ATTEMPTS: $last_reason (before=$(pl1_fmt_watts "$before"))"
  sleep "$CPU_PL1_RETRY_DELAY"
done

live=$(cat -- "$LIMIT_FILE" 2>/dev/null) || live=""
log "FAILED after $CPU_PL1_ATTEMPTS attempts: $last_reason live=$(pl1_fmt_watts "$live")"
write_status \
  "FAIL time=$(date -Is) reason=$last_reason live=$(pl1_fmt_watts "$live") attempts=$CPU_PL1_ATTEMPTS"
exit 1
