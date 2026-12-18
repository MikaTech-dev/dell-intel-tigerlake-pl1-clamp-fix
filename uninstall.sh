#!/usr/bin/env bash
# Remove intel-rapl-mmio-pl1 files, units, config, state and the polkit rule.
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mikatech-dev

set -euo pipefail

SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ -r "$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh" ]; then
  # shellcheck source=bin/intel-rapl-mmio-pl1-common.sh
  . "$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh"
elif [ -r /usr/local/lib/intel-rapl-mmio-pl1/common.sh ]; then
  # shellcheck source=/dev/null
  . /usr/local/lib/intel-rapl-mmio-pl1/common.sh
else
  echo "uninstall.sh: common helper not found" >&2
  exit 1
fi

PL1_LOG_PREFIX=uninstall.sh
pl1_resolve_sudo_user uninstall.sh
run_as_user() { pl1_run_as_user "$@"; }

TX_ACTIVE=0
ROLLBACK_RUNNING=0
SYS_WAS_ACTIVE=0
SYS_WAS_ENABLED=0
USER_WAS_ACTIVE=0
USER_WAS_ENABLED=0

record_service_state() {
  if systemctl is-active --quiet intel-rapl-mmio-pl1.service 2>/dev/null; then SYS_WAS_ACTIVE=1; fi
  if systemctl is-enabled --quiet intel-rapl-mmio-pl1.service 2>/dev/null; then SYS_WAS_ENABLED=1; fi
  if [ -S "/run/user/$TARGET_UID/bus" ]; then
    if run_as_user systemctl --user is-active --quiet intel-rapl-mmio-pl1-report.service 2>/dev/null; then USER_WAS_ACTIVE=1; fi
    if run_as_user systemctl --user is-enabled --quiet intel-rapl-mmio-pl1-report.service 2>/dev/null; then USER_WAS_ENABLED=1; fi
  fi
}

save_paths() {
  local path
  for path in \
    "$TARGET_HOME/.config/systemd/user/intel-rapl-mmio-pl1-report.service" \
    "$TARGET_HOME/.config/systemd/user/graphical-session.target.wants/intel-rapl-mmio-pl1-report.service" \
    /etc/systemd/system/multi-user.target.wants/intel-rapl-mmio-pl1.service \
    /etc/systemd/system/intel-rapl-mmio-pl1.service \
    /usr/local/bin/intel-rapl-mmio-pl1-fix.sh \
    /usr/local/bin/intel-rapl-mmio-pl1-report.sh \
    /usr/local/bin/intel-rapl-mmio-pl1-edit.sh \
    /usr/local/lib/intel-rapl-mmio-pl1 \
    /etc/intel-rapl-mmio-pl1.conf \
    /etc/polkit-1/rules.d/60-intel-rapl-mmio-pl1.rules \
    /run/intel-rapl-mmio-pl1.status \
    /run/intel-rapl-mmio-pl1.status.boot-captured \
    /run/intel-rapl-mmio-pl1.status.success-notified \
    /run/intel-rapl-mmio-pl1 \
    /var/lib/intel-rapl-mmio-pl1; do
    pl1_tx_save "$path" || return 1
  done
}

uninstall_rollback() {
  [ "$TX_ACTIVE" -eq 1 ] || return 0
  [ "$ROLLBACK_RUNNING" -eq 1 ] && return 0
  ROLLBACK_RUNNING=1
  TX_ACTIVE=0
  trap - INT TERM HUP QUIT
  set +e
  echo "Rolling back uninstall..." >&2
  pl1_tx_rollback
  systemctl daemon-reload >/dev/null 2>&1
  if [ "$SYS_WAS_ENABLED" -eq 1 ]; then systemctl enable intel-rapl-mmio-pl1.service >/dev/null 2>&1; fi
  if [ "$SYS_WAS_ACTIVE" -eq 1 ]; then systemctl start intel-rapl-mmio-pl1.service >/dev/null 2>&1; fi
  if [ -S "/run/user/$TARGET_UID/bus" ]; then
    run_as_user systemctl --user daemon-reload >/dev/null 2>&1
    if [ "$USER_WAS_ENABLED" -eq 1 ]; then
      run_as_user systemctl --user enable intel-rapl-mmio-pl1-report.service >/dev/null 2>&1
    fi
    if [ "$USER_WAS_ACTIVE" -eq 1 ]; then
      run_as_user systemctl --user start intel-rapl-mmio-pl1-report.service >/dev/null 2>&1
    fi
  fi
  echo "Rollback complete." >&2
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 131' QUIT
trap 'uninstall_rollback' EXIT

pl1_tx_begin || pl1_die "cannot create rollback directory"
TX_ACTIVE=1
record_service_state
save_paths || pl1_die "cannot snapshot installed files"

echo "==> Removing login notification unit"
if [ -S "/run/user/$TARGET_UID/bus" ]; then
  run_as_user systemctl --user disable --now intel-rapl-mmio-pl1-report.service 2>/dev/null || true
fi
if [ -n "$TARGET_HOME" ]; then
  rm -f "$TARGET_HOME/.config/systemd/user/intel-rapl-mmio-pl1-report.service"
  rm -f "$TARGET_HOME/.config/systemd/user/graphical-session.target.wants/intel-rapl-mmio-pl1-report.service"
fi
if [ -S "/run/user/$TARGET_UID/bus" ]; then
  run_as_user systemctl --user daemon-reload 2>/dev/null || true
fi

echo "==> Removing system service"
systemctl disable --now intel-rapl-mmio-pl1.service 2>/dev/null || true
rm -f /etc/systemd/system/multi-user.target.wants/intel-rapl-mmio-pl1.service
rm -f /etc/systemd/system/intel-rapl-mmio-pl1.service
systemctl daemon-reload

echo "==> Removing scripts, config, polkit rule, status and state"
rm -f /usr/local/bin/intel-rapl-mmio-pl1-fix.sh
rm -f /usr/local/bin/intel-rapl-mmio-pl1-report.sh
rm -f /usr/local/bin/intel-rapl-mmio-pl1-edit.sh
rm -f /usr/local/lib/intel-rapl-mmio-pl1/common.sh
rmdir /usr/local/lib/intel-rapl-mmio-pl1 2>/dev/null || true
rm -f /etc/intel-rapl-mmio-pl1.conf
rm -f /etc/polkit-1/rules.d/60-intel-rapl-mmio-pl1.rules
rm -f /run/intel-rapl-mmio-pl1.status /run/intel-rapl-mmio-pl1.status.boot-captured /run/intel-rapl-mmio-pl1.status.success-notified
rm -rf /run/intel-rapl-mmio-pl1
rm -rf /var/lib/intel-rapl-mmio-pl1

TX_ACTIVE=0
pl1_tx_commit
echo
echo "Uninstalled. The current power limit stays applied until reboot."
