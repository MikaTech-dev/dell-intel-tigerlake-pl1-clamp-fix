#!/usr/bin/env bash
# Show, change or revert the Intel RAPL MMIO package power limit.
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
  echo "intel-rapl-mmio-pl1-edit: common helper not found" >&2
  exit 1
fi

SERVICE_NAME=intel-rapl-mmio-pl1.service

usage() {
  cat <<EOF
Usage: sudo $(basename "$0") [OPTION]

With no options, show the current setup and offer to edit or revert the limit.

  --show        print the setup summary and exit
  --set WATTS   set the target limit in whole watts, enable the fix and apply it
  --revert      restore the saved original limit and disable the fix
  -h, --help    show this help
EOF
}

if [ "$(id -u)" -ne 0 ]; then
  echo "intel-rapl-mmio-pl1-edit: must be run with sudo (root). Run: sudo $(basename "$0")" >&2
  exit 1
fi

MODE=interactive
SET_WATTS=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --show)
      [ "$MODE" = interactive ] || { echo "intel-rapl-mmio-pl1-edit: choose one option" >&2; exit 2; }
      MODE=show
      ;;
    --set)
      [ "$MODE" = interactive ] || { echo "intel-rapl-mmio-pl1-edit: choose one option" >&2; exit 2; }
      [ "$#" -ge 2 ] || { echo "intel-rapl-mmio-pl1-edit: --set requires a wattage" >&2; exit 2; }
      MODE=set
      SET_WATTS=$2
      shift
      ;;
    --revert)
      [ "$MODE" = interactive ] || { echo "intel-rapl-mmio-pl1-edit: choose one option" >&2; exit 2; }
      MODE=revert
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "intel-rapl-mmio-pl1-edit: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

CONF=$(pl1_resolve_config "$SCRIPT_DIR")
pl1_load_config "$CONF" || exit 1

TX_ACTIVE=0
ROLLBACK_RUNNING=0
PRE_LIVE=""
PRE_SERVICE_ACTIVE=0

edit_rollback() {
  [ "$TX_ACTIVE" -eq 1 ] || return 0
  [ "$ROLLBACK_RUNNING" -eq 1 ] && return 0
  ROLLBACK_RUNNING=1
  TX_ACTIVE=0
  trap - INT TERM HUP QUIT
  set +e
  echo "Rolling back changes..." >&2
  pl1_tx_rollback
  if [ "$PRE_SERVICE_ACTIVE" -eq 1 ]; then
    systemctl restart "$SERVICE_NAME" >/dev/null 2>&1
  else
    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1
  fi
  if [ -n "$PRE_LIVE" ] && ! pl1_restore_live "$PRE_LIVE"; then
    echo "WARNING: could not restore previous limit $(pl1_fmt_watts_ui "$PRE_LIVE"); check $CPU_PL1_FILE" >&2
  fi
  echo "Rollback complete." >&2
}

begin_edit_tx() {
  pl1_tx_begin || { echo "intel-rapl-mmio-pl1-edit: cannot create rollback directory" >&2; return 1; }
  TX_ACTIVE=1
  PRE_LIVE=$(pl1_read_live) || PRE_LIVE=""
  PRE_SERVICE_ACTIVE=0
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then PRE_SERVICE_ACTIVE=1; fi
  if ! pl1_tx_save "$CONF" || ! pl1_tx_save "$CPU_PL1_STATUS_FILE"; then
    edit_rollback
    return 1
  fi
  return 0
}

notify_success() {
  local user=${SUDO_USER:-}
  [ -n "$user" ] && [ "$user" != root ] || return 1
  TARGET_USER=$user
  TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null) || return 1
  pl1_run_as_user "$SCRIPT_DIR/intel-rapl-mmio-pl1-report.sh" --notify-success >/dev/null 2>&1
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 131' QUIT
trap 'edit_rollback' EXIT

validate_target() {
  local watts=$1 max_uw
  if ! pl1_is_uint "$watts" || [ "${#watts}" -gt 9 ] || [ "$watts" -eq 0 ]; then
    echo "invalid wattage: enter a positive whole number of watts" >&2
    return 1
  fi
  max_uw=$(pl1_platform_max_uw) || {
    echo "platform maximum not readable: $(pl1_platform_max_file)" >&2
    return 1
  }
  if ! pl1_watts_fits_max "$watts" "$max_uw"; then
    echo "target ${watts} W exceeds platform maximum $(pl1_fmt_watts_ui "$max_uw")" >&2
    return 1
  fi
  return 0
}

do_set() {
  local watts=$1 expected live
  validate_target "$watts" || return 1
  begin_edit_tx || return 1
  if ! pl1_write_config "$CONF" "$CONF" "$watts" 1 "$CPU_PL1_SAVE_ORIGINAL"; then
    edit_rollback
    return 1
  fi
  if ! systemctl restart "$SERVICE_NAME"; then
    echo "intel-rapl-mmio-pl1-edit: failed to restart $SERVICE_NAME" >&2
    edit_rollback
    return 1
  fi
  expected=$((watts * 1000000))
  live=$(pl1_read_live) || live=""
  if [ "$live" != "$expected" ]; then
    echo "intel-rapl-mmio-pl1-edit: limit did not verify: expected ${watts} W, got $(pl1_fmt_watts_ui "$live")" >&2
    edit_rollback
    return 1
  fi
  TX_ACTIVE=0
  pl1_tx_commit
  if notify_success; then
    : >"${CPU_PL1_STATUS_FILE}.success-notified" 2>/dev/null || true
  fi
  echo "Limit set to ${watts} W; fix enabled."
  return 0
}

do_revert() {
  local orig rc=0 attempt live err reason="unknown" ok=0
  orig=$(pl1_get_original) || rc=$?
  case "$rc" in
    0) ;;
    2)
      echo "intel-rapl-mmio-pl1-edit: no original limit saved; cannot revert (use --set to change the limit)" >&2
      return 1
      ;;
    *)
      echo "intel-rapl-mmio-pl1-edit: stored original limit file is invalid or unsafe: $CPU_PL1_ORIGINAL_FILE" >&2
      return 1
      ;;
  esac
  begin_edit_tx || return 1
  for ((attempt = 1; attempt <= CPU_PL1_ATTEMPTS; attempt++)); do
    if [ ! -r "$CPU_PL1_FILE" ] || [ ! -w "$CPU_PL1_FILE" ]; then
      reason="missing_or_unwritable:$CPU_PL1_FILE"
      sleep "$CPU_PL1_RETRY_DELAY"
      continue
    fi
    err=$(printf '%s\n' "$orig" >"$CPU_PL1_FILE" 2>&1)
    if [ -n "$err" ]; then
      reason="write_failed:${err//$'\n'/ }"
      sleep "$CPU_PL1_RETRY_DELAY"
      continue
    fi
    sleep "$CPU_PL1_VERIFY_DELAY"
    live=$(pl1_read_live) || live=""
    if [ "$live" = "$orig" ]; then
      ok=1
      break
    fi
    reason="readback_mismatch:got=$(pl1_fmt_watts "$live"):wanted=$(pl1_fmt_watts "$orig")"
    sleep "$CPU_PL1_RETRY_DELAY"
  done
  if [ "$ok" -ne 1 ]; then
    echo "intel-rapl-mmio-pl1-edit: revert failed: $reason" >&2
    edit_rollback
    return 1
  fi
  if ! pl1_write_config "$CONF" "$CONF" "$CPU_PL1_WATTS" 0 "$CPU_PL1_SAVE_ORIGINAL"; then
    edit_rollback
    return 1
  fi
  if ! pl1_write_status \
    "DISABLED time=$(date -Is) reason=reverted value=$(pl1_fmt_watts "$orig")" \
    "$CPU_PL1_STATUS_FILE"; then
    echo "intel-rapl-mmio-pl1-edit: warning: failed to write status file: $CPU_PL1_STATUS_FILE" >&2
  fi
  TX_ACTIVE=0
  pl1_tx_commit
  echo "Reverted to original limit $(pl1_fmt_watts_ui "$orig"); fix disabled."
  return 0
}

run_interactive() {
  local choice max_uw
  while :; do
    echo
    pl1_show_setup "$CPU_PL1_WATTS" "(configured)"
    printf '\nActions:\n'
    printf '  1) Change limit in watts\n'
    printf '  2) Revert to original limit and disable fix\n'
    printf '  q) Quit\n'
    printf 'Type 1, 2 or q, then press Enter: '
    if ! IFS= read -r choice; then
      printf '\n'
      return 1
    fi
    case "$choice" in
      1|e|edit)
        max_uw=$(pl1_platform_max_uw) || {
          echo "intel-rapl-mmio-pl1-edit: platform maximum not readable: $(pl1_platform_max_file)" >&2
          continue
        }
        if ! pl1_prompt_watts "$CPU_PL1_WATTS" "$max_uw"; then
          echo "intel-rapl-mmio-pl1-edit: no value entered; nothing changed" >&2
          return 1
        fi
        do_set "$PL1_REPLY" && return 0 || return 1
        ;;
      2|r|revert)
        if do_revert; then
          return 0
        fi
        ;;
      q|Q|quit|exit)
        return 0
        ;;
      '')
        continue
        ;;
      *)
        printf 'Unknown choice: %s\n' "$choice"
        ;;
    esac
  done
}

case "$MODE" in
  show)
    pl1_show_setup "$CPU_PL1_WATTS" "(configured)"
    ;;
  set)
    do_set "$SET_WATTS" || exit 1
    ;;
  revert)
    do_revert || exit 1
    ;;
  interactive)
    run_interactive || exit 1
    ;;
esac
