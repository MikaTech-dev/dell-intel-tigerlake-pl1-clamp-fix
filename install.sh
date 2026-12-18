#!/usr/bin/env bash
# Install intel-rapl-mmio-pl1 after preflight and simulation checks.
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mikatech-dev

set -euo pipefail

SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh" ]; then
  echo "install.sh: common helper not found: $SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh" >&2
  exit 1
fi
# shellcheck source=bin/intel-rapl-mmio-pl1-common.sh
. "$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh"

ASSUME_YES=0
CHECK_ONLY=0
TMP_DIR=""
INSTALL_TX_ACTIVE=0
ROLLBACK_RUNNING=0
PRE_LIVE=""
SYS_WAS_ACTIVE=0
SYS_WAS_ENABLED=0
USER_WAS_ACTIVE=0
USER_WAS_ENABLED=0

usage() {
  cat <<EOF
Usage: sudo ./install.sh [--check] [--yes]

  --check    run preflight checks and tests only; do not install
  --yes, -y  skip prompts and use defaults
  -h, --help show this help

After install:
  Check service : systemctl status intel-rapl-mmio-pl1.service
  Check limit   : ${PL1_BIN_DIR:-/usr/local/bin}/intel-rapl-mmio-pl1-report.sh --check
  Show the demo : ${PL1_BIN_DIR:-/usr/local/bin}/intel-rapl-mmio-pl1-report.sh --demo
  Change/revert : sudo ${PL1_BIN_DIR:-/usr/local/bin}/intel-rapl-mmio-pl1-edit.sh
EOF
}

PL1_LOG_PREFIX=install.sh
die() { pl1_die "$@"; }

cleanup() {
  if [ "$INSTALL_TX_ACTIVE" -eq 1 ]; then
    install_rollback
  fi
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf -- "$TMP_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 131' QUIT

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) CHECK_ONLY=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "install.sh: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

pl1_resolve_sudo_user install.sh

# Keep source files and test path overrides local to this install.
SRC_CONF=${PL1_SRC_CONF:-$SRC_DIR/config/intel-rapl-mmio-pl1.conf}
CONF_PATH=${PL1_CONF_PATH:-/etc/intel-rapl-mmio-pl1.conf}
BIN_DIR=${PL1_BIN_DIR:-/usr/local/bin}
LIB_DIR=${PL1_LIB_DIR:-/usr/local/lib/intel-rapl-mmio-pl1}
SYSTEMD_DIR=${PL1_SYSTEMD_DIR:-/etc/systemd/system}
POLKIT_DIR=${PL1_POLKIT_DIR:-/etc/polkit-1/rules.d}
USER_BUS=${PL1_USER_BUS:-/run/user/$TARGET_UID/bus}
USER_UNIT_DIR=${PL1_USER_UNIT_DIR:-$TARGET_HOME/.config/systemd/user}
SKIP_PREFLIGHT_TESTS=${PL1_SKIP_PREFLIGHT_TESTS:-0}
SKIP_NOTIFICATION_CHECK=${PL1_SKIP_NOTIFICATION_CHECK:-$SKIP_PREFLIGHT_TESTS}
SKIP_CHOWN=${PL1_INSTALL_SKIP_CHOWN:-0}

for f in bin/intel-rapl-mmio-pl1-common.sh \
         bin/intel-rapl-mmio-pl1-fix.sh \
         bin/intel-rapl-mmio-pl1-report.sh \
         bin/intel-rapl-mmio-pl1-edit.sh \
         config/intel-rapl-mmio-pl1.conf \
         tests/run-tests.sh \
         systemd/intel-rapl-mmio-pl1.service \
         systemd/intel-rapl-mmio-pl1-report.service \
         polkit/60-intel-rapl-mmio-pl1.rules.in; do
  [ -f "$SRC_DIR/$f" ] || die "missing source file: $f"
done
[ -f "$SRC_CONF" ] || die "missing config source file: $SRC_CONF"

if [ -e "$CONF_PATH" ] || [ -L "$CONF_PATH" ]; then
  EFFECTIVE_SOURCE=$CONF_PATH
  TARGET_LABEL="(existing config)"
else
  TMP_DIR=$(mktemp -d) || die "cannot create temporary directory"
  EFFECTIVE_SOURCE="$TMP_DIR/repo-template.conf"
  cp -- "$SRC_CONF" "$EFFECTIVE_SOURCE" || die "cannot read config template: $SRC_CONF"
  chmod 0600 "$EFFECTIVE_SOURCE" || die "cannot stage config template"
  chown root:root "$EFFECTIVE_SOURCE" || die "cannot stage config template"
  TARGET_LABEL="(default)"
fi
pl1_load_config "$EFFECTIVE_SOURCE" || die "config check failed; nothing was installed"
DEFAULT_WATTS=$CPU_PL1_WATTS

run_as_user() { pl1_run_as_user "$@"; }

record_service_state() {
  if systemctl is-active --quiet intel-rapl-mmio-pl1.service 2>/dev/null; then SYS_WAS_ACTIVE=1; fi
  if systemctl is-enabled --quiet intel-rapl-mmio-pl1.service 2>/dev/null; then SYS_WAS_ENABLED=1; fi
  if [ -S "$USER_BUS" ]; then
    if run_as_user systemctl --user is-active --quiet intel-rapl-mmio-pl1-report.service 2>/dev/null; then USER_WAS_ACTIVE=1; fi
    if run_as_user systemctl --user is-enabled --quiet intel-rapl-mmio-pl1-report.service 2>/dev/null; then USER_WAS_ENABLED=1; fi
  fi
}

install_save_paths() {
  local path
  for path in \
    "$CONF_PATH" \
    "$LIB_DIR" \
    "$BIN_DIR/intel-rapl-mmio-pl1-fix.sh" \
    "$BIN_DIR/intel-rapl-mmio-pl1-report.sh" \
    "$BIN_DIR/intel-rapl-mmio-pl1-edit.sh" \
    "$SYSTEMD_DIR/intel-rapl-mmio-pl1.service" \
    "$SYSTEMD_DIR/multi-user.target.wants/intel-rapl-mmio-pl1.service" \
    "$POLKIT_DIR/60-intel-rapl-mmio-pl1.rules" \
    "$USER_UNIT_DIR/intel-rapl-mmio-pl1-report.service" \
    "$USER_UNIT_DIR/graphical-session.target.wants/intel-rapl-mmio-pl1-report.service" \
    "$CPU_PL1_STATUS_FILE" \
    "$CPU_PL1_STATUS_FILE.boot-captured" \
    "$CPU_PL1_STATUS_FILE.success-notified" \
    "$CPU_PL1_ORIGINAL_FILE"; do
    pl1_tx_save "$path" || return 1
  done
  for path in "${CPU_PL1_ORIGINAL_FILE%/*}" "${CPU_PL1_STATUS_FILE%/*}"; do
    if [ -n "$path" ] && [ ! -e "$path" ]; then
      pl1_tx_save "$path" || return 1
    fi
  done
}

install_rollback() {
  [ "$INSTALL_TX_ACTIVE" -eq 1 ] || return 0
  [ "$ROLLBACK_RUNNING" -eq 1 ] && return 0
  ROLLBACK_RUNNING=1
  INSTALL_TX_ACTIVE=0
  trap - INT TERM HUP QUIT
  set +e
  echo "Rolling back installation..." >&2
  systemctl disable --now intel-rapl-mmio-pl1.service >/dev/null 2>&1
  if [ -S "$USER_BUS" ]; then
    run_as_user systemctl --user disable --now intel-rapl-mmio-pl1-report.service >/dev/null 2>&1
  fi
  pl1_tx_rollback
  systemctl daemon-reload >/dev/null 2>&1
  if [ -S "$USER_BUS" ]; then
    run_as_user systemctl --user daemon-reload >/dev/null 2>&1
  fi
  if [ "$SYS_WAS_ENABLED" -eq 1 ]; then systemctl enable intel-rapl-mmio-pl1.service >/dev/null 2>&1; fi
  if [ "$SYS_WAS_ACTIVE" -eq 1 ]; then systemctl start intel-rapl-mmio-pl1.service >/dev/null 2>&1; fi
  if [ -S "$USER_BUS" ] && [ "$USER_WAS_ENABLED" -eq 1 ]; then
    run_as_user systemctl --user enable intel-rapl-mmio-pl1-report.service >/dev/null 2>&1
  fi
  if [ -S "$USER_BUS" ] && [ "$USER_WAS_ACTIVE" -eq 1 ]; then
    run_as_user systemctl --user start intel-rapl-mmio-pl1-report.service >/dev/null 2>&1
  fi
  if [ -n "$PRE_LIVE" ]; then
    if ! pl1_restore_live "$PRE_LIVE"; then
      echo "WARNING: could not restore the previous power limit $(pl1_fmt_watts_ui "$PRE_LIVE"); check $CPU_PL1_FILE" >&2
    fi
  fi
  echo "Rollback complete." >&2
}

MAX_UW=""
run_environment_checks() {
  local cmd max_uw live help unit_rc unit_out
  echo "==> Checking environment"
  for cmd in "${PL1_REQUIRED_COMMANDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      die "missing required command: $cmd (nothing was installed)"
    fi
  done
  echo "    required commands: ok"

  if [ -S "$USER_BUS" ]; then
    echo "    session bus: ok"
  else
    echo "    WARNING: session bus not found: $USER_BUS" >&2
  fi

  max_uw=$(pl1_platform_max_uw) || die "platform maximum not readable: $(pl1_platform_max_file)"
  MAX_UW=$max_uw
  [ -e "$CPU_PL1_FILE" ] || die "limit knob not found: $CPU_PL1_FILE"
  [ -r "$CPU_PL1_FILE" ] || die "limit knob not readable: $CPU_PL1_FILE"
  [ -w "$CPU_PL1_FILE" ] || die "limit knob not writable: $CPU_PL1_FILE"
  live=$(pl1_read_live) || die "limit knob is not a numeric value: $CPU_PL1_FILE"
  if ! pl1_watts_fits_max "$CPU_PL1_WATTS" "$max_uw"; then
    die "configured target ${CPU_PL1_WATTS} W exceeds platform maximum $(pl1_fmt_watts_ui "$max_uw")"
  fi
  echo "    hardware: limit knob ok (current $(pl1_fmt_watts_ui "$live"), maximum $(pl1_fmt_watts_ui "$max_uw"))"

  if ! command -v notify-send >/dev/null 2>&1; then
    die "notify-send not found (install libnotify)"
  fi
  help=$(notify-send --help 2>&1 || true)
  case "$help" in
    *--action*) ;;
    *) die "notify-send does not support --action (libnotify 0.8.x required)" ;;
  esac
  echo "    notify-send: ok"

  if command -v pkaction >/dev/null 2>&1; then
    if ! pkaction --action-id org.freedesktop.systemd1.manage-units >/dev/null 2>&1 && \
       [ ! -f /usr/share/polkit-1/actions/org.freedesktop.systemd1.policy ]; then
      die "polkit systemd1 manage-units action not available"
    fi
  elif [ ! -f /usr/share/polkit-1/actions/org.freedesktop.systemd1.policy ]; then
    die "polkit not available (org.freedesktop.systemd1.policy not found)"
  fi
  echo "    polkit: ok"

  pl1_check_state_permissions || die "state permissions check failed; nothing was installed"
  echo "    state permissions: ok"

  unit_rc=0
  unit_out=$(pl1_verify_units "$SRC_DIR" 2>&1) || unit_rc=$?
  case "$unit_rc" in
    0) echo "    systemd units: ok" ;;
    2) echo "    WARNING: systemd-analyze not found; unit verification skipped" >&2 ;;
    *) die "systemd unit verification failed: ${unit_out:-unknown error}" ;;
  esac
}

run_notification_check() {
  local success_out demo_out
  if [ "$SKIP_NOTIFICATION_CHECK" != 1 ] && [ -S "$USER_BUS" ] && [ "$ASSUME_YES" -ne 1 ]; then
    echo "==> Checking desktop notifications (close the success notification, then click Retry or Dismiss on the failure notification)"
    success_out=$(run_as_user "$SRC_DIR/bin/intel-rapl-mmio-pl1-report.sh" --success-check 2>&1) \
      || die "success notification check failed: ${success_out:-notify-send error}"
    case "$success_out" in
      *"success notification dismissed"*) ;;
      *) die "success notification was not closed" ;;
    esac
    demo_out=$(run_as_user "$SRC_DIR/bin/intel-rapl-mmio-pl1-report.sh" --demo 2>&1) \
      || die "failure notification check failed: ${demo_out:-notify-send error}"
    case "$demo_out" in
      *"Retry clicked"*|*"notification dismissed"*)
        echo "    notification check: ok"
        ;;
      *)
        die "failure notification button was not clicked"
        ;;
    esac
  fi
}

run_environment_checks

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "==> Running preflight checks and tests"
  if [ "$SKIP_PREFLIGHT_TESTS" != 1 ]; then
    if ! TARGET_USER="$TARGET_USER" TARGET_UID="$TARGET_UID" TARGET_HOME="$TARGET_HOME" \
         CPU_PL1_TEST_CONF="$EFFECTIVE_SOURCE" \
         bash "$SRC_DIR/tests/run-tests.sh"; then
      die "checks failed; nothing was installed"
    fi
  fi
  run_notification_check
  echo "All checks passed."
  echo "Check-only mode; nothing installed."
  exit 0
fi

echo
pl1_show_setup "$DEFAULT_WATTS" "$TARGET_LABEL"

if [ "$ASSUME_YES" -eq 1 ]; then
  CHOSEN_WATTS=$DEFAULT_WATTS
else
  pl1_prompt_watts "$DEFAULT_WATTS" "$MAX_UW" || die "no wattage entered; nothing was installed"
  CHOSEN_WATTS=$PL1_REPLY
fi

LIVE_BEFORE=$(pl1_read_live) || LIVE_BEFORE=""
SAVE_DECISION=$CPU_PL1_SAVE_ORIGINAL
CAPTURE_NOW=0
orig_rc=0
pl1_get_original >/dev/null || orig_rc=$?
case "$orig_rc" in
  0)
    ;;
  2)
    target_uw=$((CHOSEN_WATTS * 1000000))
    if [ -n "$LIVE_BEFORE" ] && [ "$LIVE_BEFORE" != "$target_uw" ]; then
      question="Save current limit ($(pl1_fmt_watts_ui "$LIVE_BEFORE")) for later restore?"
      if [ "$ASSUME_YES" -eq 1 ]; then
        answer=y
      else
        pl1_prompt_yes_no "$question" y || die "no answer entered; nothing was installed"
        answer=$PL1_REPLY
      fi
      if [ "$answer" = y ]; then
        SAVE_DECISION=1
        CAPTURE_NOW=1
      else
        SAVE_DECISION=0
        CAPTURE_NOW=0
      fi
    else
      question="Save original limit on next boot for later restore?"
      if [ "$ASSUME_YES" -eq 1 ]; then
        answer=y
      else
        pl1_prompt_yes_no "$question" y || die "no answer entered; nothing was installed"
        answer=$PL1_REPLY
      fi
      if [ "$answer" = y ]; then
        SAVE_DECISION=1
      else
        SAVE_DECISION=0
      fi
    fi
    ;;
  *)
    die "original limit file is invalid or unsafe: $CPU_PL1_ORIGINAL_FILE"
    ;;
esac

[ -n "$TMP_DIR" ] || TMP_DIR=$(mktemp -d) || die "cannot create temporary directory"
EFFECTIVE_CONF="$TMP_DIR/intel-rapl-mmio-pl1.conf"
pl1_write_config "$EFFECTIVE_SOURCE" "$EFFECTIVE_CONF" "$CHOSEN_WATTS" 1 "$SAVE_DECISION" \
  || die "could not prepare effective config; nothing was installed"

if [ "$SKIP_PREFLIGHT_TESTS" != 1 ]; then
  echo "==> Running preflight checks and tests"
  if ! TARGET_USER="$TARGET_USER" TARGET_UID="$TARGET_UID" TARGET_HOME="$TARGET_HOME" \
       CPU_PL1_TEST_CONF="$EFFECTIVE_CONF" \
       bash "$SRC_DIR/tests/run-tests.sh"; then
    die "checks failed; nothing was installed"
  fi
  echo "All checks passed."
fi

if [ "$ASSUME_YES" -ne 1 ]; then
  if ! pl1_prompt_yes_no "Install and apply ${CHOSEN_WATTS} W?" n; then
    echo "No answer entered; installation cancelled."
    exit 0
  fi
  if [ "$PL1_REPLY" != y ]; then
    echo "Installation cancelled."
    exit 0
  fi
fi

pl1_tx_begin || die "cannot create rollback directory; nothing was installed"
INSTALL_TX_ACTIVE=1
PRE_LIVE=$(pl1_read_live) || PRE_LIVE=""
record_service_state
install_save_paths || die "cannot snapshot existing files; nothing was installed"

FAILURES=()
fail_step() {
  FAILURES+=("$1")
  printf '    ERROR: %s\n' "$1" >&2
}

echo "==> Installing configuration to $CONF_PATH"
pl1_write_config "$EFFECTIVE_SOURCE" "$CONF_PATH" "$CHOSEN_WATTS" 1 "$SAVE_DECISION" \
  || die "failed to install config: $CONF_PATH"

echo "==> Installing scripts"
install -d -m0755 "$LIB_DIR" || die "failed to create lib directory"
install -Dm0644 "$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh" "$LIB_DIR/common.sh" \
  || die "failed to install common helper"
for s in fix report edit; do
  install -Dm0755 "$SRC_DIR/bin/intel-rapl-mmio-pl1-$s.sh" \
    "$BIN_DIR/intel-rapl-mmio-pl1-$s.sh" \
    || die "failed to install $s script"
done

if [ "$CAPTURE_NOW" -eq 1 ]; then
  now_live=$(pl1_read_live) || now_live=""
  target_uw=$((CHOSEN_WATTS * 1000000))
  if [ -n "$now_live" ] && [ "$now_live" != "$target_uw" ]; then
    if pl1_capture_original "$now_live"; then
      echo "    saved original limit $(pl1_fmt_watts_ui "$now_live") for revert"
    else
      fail_step "could not save original limit; revert will be unavailable"
    fi
  else
    echo "    original limit not captured now; it will be captured on the next boot before applying the fix"
  fi
fi

echo "==> Installing and starting system service"
install -Dm0644 "$SRC_DIR/systemd/intel-rapl-mmio-pl1.service" \
  "$SYSTEMD_DIR/intel-rapl-mmio-pl1.service" \
  || die "failed to install system service"
if ! systemctl daemon-reload; then
  fail_step "systemctl daemon-reload failed; run: sudo systemctl daemon-reload"
fi
if ! systemctl enable intel-rapl-mmio-pl1.service; then
  fail_step "could not enable intel-rapl-mmio-pl1.service; run: sudo systemctl enable intel-rapl-mmio-pl1.service"
fi
if [ "${#FAILURES[@]}" -gt 0 ]; then
  fail_step "skipping intel-rapl-mmio-pl1.service start due to earlier errors"
else
  mkdir -m 0755 -p -- "${CPU_PL1_STATUS_FILE%/*}" 2>/dev/null || true
  : >"${CPU_PL1_STATUS_FILE}.boot-captured" 2>/dev/null || true
  if ! systemctl restart intel-rapl-mmio-pl1.service; then
    fail_step "intel-rapl-mmio-pl1.service failed to start; see: systemctl status intel-rapl-mmio-pl1.service and retry: sudo systemctl restart intel-rapl-mmio-pl1.service"
  else
    echo "    service started"
  fi
fi

echo "==> Installing polkit rule for $TARGET_USER"
install -d -m0755 "$POLKIT_DIR" || die "failed to create polkit rule directory"
rule_file="$POLKIT_DIR/60-intel-rapl-mmio-pl1.rules"
rule_tmp=$(mktemp "$POLKIT_DIR/.60-intel-rapl-mmio-pl1.XXXXXX") \
  || die "failed to create temporary polkit rule"
if ! awk -v user="$TARGET_USER" '{ gsub(/@USER@/, user); print }' \
     "$SRC_DIR/polkit/60-intel-rapl-mmio-pl1.rules.in" >"$rule_tmp"; then
  rm -f -- "$rule_tmp"
  die "failed to write polkit rule"
fi
chmod 0644 "$rule_tmp" || { rm -f -- "$rule_tmp"; die "failed to chmod polkit rule"; }
chown root:root "$rule_tmp" || { rm -f -- "$rule_tmp"; die "failed to chown polkit rule"; }
mv -f -- "$rule_tmp" "$rule_file" || { rm -f -- "$rule_tmp"; die "failed to install polkit rule"; }

echo "==> Installing login notification unit for $TARGET_USER"
if [ "$SKIP_CHOWN" = 1 ]; then
  install -d -m0755 "$USER_UNIT_DIR" || die "failed to create user unit directory"
  install -m0644 "$SRC_DIR/systemd/intel-rapl-mmio-pl1-report.service" \
    "$USER_UNIT_DIR/intel-rapl-mmio-pl1-report.service" \
    || die "failed to install login notification unit"
else
  install -d -m0755 -o "$TARGET_UID" -g "$TARGET_GID" "$USER_UNIT_DIR" \
    || die "failed to create user unit directory"
  install -m0644 -o "$TARGET_UID" -g "$TARGET_GID" \
    "$SRC_DIR/systemd/intel-rapl-mmio-pl1-report.service" \
    "$USER_UNIT_DIR/intel-rapl-mmio-pl1-report.service" \
    || die "failed to install login notification unit"
fi
if [ -S "$USER_BUS" ] && \
   run_as_user systemctl --user daemon-reload && \
   run_as_user systemctl --user enable intel-rapl-mmio-pl1-report.service; then
  echo "    enabled for graphical login"
else
  fail_step "could not enable login unit for $TARGET_USER; run as $TARGET_USER: systemctl --user daemon-reload && systemctl --user enable intel-rapl-mmio-pl1-report.service"
fi

if [ "${#FAILURES[@]}" -gt 0 ]; then
  echo
  echo "Installation completed with errors:" >&2
  for failure in "${FAILURES[@]}"; do
    printf '  - %s\n' "$failure" >&2
  done
  exit 1
fi

run_notification_check
: >"${CPU_PL1_STATUS_FILE}.success-notified" 2>/dev/null || true

echo
echo "==> Result"
echo "    config file : $CONF_PATH"
live_after=$(pl1_read_live) || live_after=""
echo "    sysfs limit : $(pl1_fmt_watts_ui "$live_after")"
orig_rc=0
orig=$(pl1_get_original) || orig_rc=$?
case "$orig_rc" in
  0) orig_text=$(pl1_fmt_watts_ui "$orig") ;;
  2)
    if [ "$SAVE_DECISION" = 1 ]; then
      orig_text="not captured yet"
    else
      orig_text="not saved (capture disabled)"
    fi
    ;;
  *) orig_text="invalid stored value" ;;
esac
echo "    original    : $orig_text"
echo "    status file : $(cat -- "$CPU_PL1_STATUS_FILE" 2>/dev/null || echo 'not written')"
echo "    fix enabled : yes"
echo
echo "Check service : systemctl status intel-rapl-mmio-pl1.service"
echo "Check limit   : $BIN_DIR/intel-rapl-mmio-pl1-report.sh --check"
echo "Show the demo : $BIN_DIR/intel-rapl-mmio-pl1-report.sh --demo"
echo "Change/revert : sudo $BIN_DIR/intel-rapl-mmio-pl1-edit.sh"

INSTALL_TX_ACTIVE=0
pl1_tx_commit
echo
echo "Installation complete."
