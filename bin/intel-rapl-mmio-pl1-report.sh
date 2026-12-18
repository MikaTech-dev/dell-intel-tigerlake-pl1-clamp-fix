#!/usr/bin/env bash
# Login check: notify with Retry/Dismiss when the limit is wrong; --demo previews it.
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
  echo "intel-rapl-mmio-pl1-report: common helper not found" >&2
  exit 1
fi

APP_NAME="Intel RAPL MMIO power limit"
SERVICE_NAME=intel-rapl-mmio-pl1.service
last_retry_error=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTION]

With no options, check the current package power limit and show a failure
notification with Retry and Dismiss buttons when it is not the configured target.
This is what runs at graphical login. It stays silent when the fix is disabled.

  --check          print the current status; exit 0 if the limit matches the target
  --demo           show the example failure notification (Retry shows success)
  --demo-success   show the example success notification and wait for it to close
  --success-check  show the success notification and wait for it to close
  --notify-success show the success notification without waiting
  -h, --help       show this help
EOF
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
  ''|--run|--check|--demo|--demo-success|--success-check|--notify-success) ;;
  *)
    usage >&2
    exit 2
    ;;
esac

CONF=$(pl1_resolve_config "$SCRIPT_DIR")
pl1_load_config "$CONF" || exit 1

LIMIT_FILE=$CPU_PL1_FILE
STATUS_FILE=$CPU_PL1_STATUS_FILE
LIMIT_UW=$((CPU_PL1_WATTS * 1000000))

current_value() {
  cat -- "$LIMIT_FILE" 2>/dev/null || true
}

status_line() {
  head -n1 "$STATUS_FILE" 2>/dev/null || true
}

failure_reason() {
  local live=$1 st=""
  if [ ! -e "$LIMIT_FILE" ]; then
    printf 'limit file not found: %s' "$LIMIT_FILE"
  elif [ -z "$live" ]; then
    printf 'limit file unreadable: %s' "$LIMIT_FILE"
  elif [ -n "$last_retry_error" ]; then
    printf 'retry failed: %s' "$last_retry_error"
  elif [ -r "$STATUS_FILE" ]; then
    st=$(status_line)
    case "$st" in
      FAIL*) printf 'boot service: %s' "$st" ;;
      OK*)   printf 'value changed after boot (%s)' "$st" ;;
      *)     printf 'boot status: %s' "$st" ;;
    esac
  else
    printf 'no status file from the boot service yet'
  fi
}

show_success() {
  local summary=$1 body=$2 wait=${3:-0}
  if [ "$wait" = 1 ]; then
    notify-send --wait -t 15000 -u normal -a "$APP_NAME" -i dialog-information "$summary" "$body"
  else
    notify-send -u normal -a "$APP_NAME" -i dialog-information "$summary" "$body"
  fi
}

success_marker() {
  printf '%s.success-notified' "$STATUS_FILE"
}

notify_boot_success() {
  local marker
  marker=$(success_marker)
  case "$(status_line)" in
    OK*changed=1*)
      [ -e "$marker" ] && return 0
      if show_success "CPU power limit applied" \
        "The long-term package power limit is now ${CPU_PL1_WATTS} W."; then
        : >"$marker" 2>/dev/null || true
        return 0
      fi
      echo "intel-rapl-mmio-pl1-report: success notification failed" >&2
      return 1
      ;;
  esac
  return 0
}

show_failure() {
  local reason=$1 live=$2 body
  body=$(printf 'The %s W package power limit is not active.\n\nCurrent: %s\nExpected: %s W\nReason: %s\n\nClick Retry to run the fix again, or Dismiss.' \
    "$CPU_PL1_WATTS" "$(pl1_fmt_watts_ui "${live:-}")" "$CPU_PL1_WATTS" "$reason")
  notify-send -u critical -a "$APP_NAME" -i dialog-error \
    -A "retry=Retry" -A "dismiss=Dismiss" \
    "CPU power limit not applied" "$body"
}

run_check() {
  local live st reason
  if [ "$CPU_PL1_ENABLED" != 1 ]; then
    live=$(current_value)
    printf 'DISABLED: fix is disabled; current limit is %s (configured target %s W).\n' \
      "$(pl1_fmt_watts_ui "${live:-}")" "$CPU_PL1_WATTS"
    return 0
  fi
  live=$(current_value)
  st=$(status_line)
  if [ "$live" = "$LIMIT_UW" ]; then
    printf 'OK: %s is %s. status: %s\n' \
      "$LIMIT_FILE" "$(pl1_fmt_watts_ui "$live")" "${st:-none}"
    return 0
  fi
  reason=$(failure_reason "$live")
  printf 'FAIL: %s is %s (expected %s W). reason: %s. status: %s\n' \
    "$LIMIT_FILE" "$(pl1_fmt_watts_ui "${live:-}")" "$CPU_PL1_WATTS" "$reason" "${st:-none}"
  return 1
}

run_real() {
  local live reason action out rc nrc
  if [ "$CPU_PL1_ENABLED" != 1 ]; then
    return 0
  fi
  if ! command -v notify-send >/dev/null 2>&1; then
    echo "intel-rapl-mmio-pl1-report: notify-send not found" >&2
    return 1
  fi

  while :; do
    live=$(current_value)
    if [ "$live" = "$LIMIT_UW" ]; then
      notify_boot_success || return 1
      return 0
    fi

    reason=$(failure_reason "$live")
    action=$(show_failure "$reason" "$live")
    nrc=$?
    if [ "$nrc" -ne 0 ]; then
      echo "intel-rapl-mmio-pl1-report: notify-send failed (exit $nrc)" >&2
      return 1
    fi
    action=${action%%$'\n'*}

    case "$action" in
      retry)
        out=$(systemctl restart "$SERVICE_NAME" 2>&1)
        rc=$?
        if [ "$rc" -ne 0 ]; then
          last_retry_error=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-180)
          [ -n "$last_retry_error" ] || last_retry_error="systemctl exit $rc"
        else
          last_retry_error=""
        fi

        live=$(current_value)
        if [ "$live" = "$LIMIT_UW" ]; then
          if ! show_success "CPU power limit applied" \
            "The long-term package power limit is now ${CPU_PL1_WATTS} W."; then
            echo "intel-rapl-mmio-pl1-report: success notification failed" >&2
            return 1
          fi
          : >"$(success_marker)" 2>/dev/null || true
          return 0
        fi
        ;;
      *)
        return 0
        ;;
    esac
  done
}

run_demo() {
  local action nrc
  if ! command -v notify-send >/dev/null 2>&1; then
    echo "intel-rapl-mmio-pl1-report: notify-send not found" >&2
    return 1
  fi

  action=$(notify-send -u critical -a "$APP_NAME" -i dialog-error \
    -A "retry=Retry" -A "dismiss=Dismiss" \
    "Demo: CPU power limit not applied" \
    $'This is an example failure notification. No system settings were changed.\n\nClick Retry to see the success notification, or Dismiss to close.')
  nrc=$?
  if [ "$nrc" -ne 0 ]; then
    echo "intel-rapl-mmio-pl1-report: notify-send failed (exit $nrc)" >&2
    return 1
  fi
  action=${action%%$'\n'*}

  case "$action" in
    retry)
      if ! show_success "Demo: CPU power limit applied" \
        "Example: the long-term package power limit is now ${CPU_PL1_WATTS} W. No changes were made."; then
        echo "intel-rapl-mmio-pl1-report: success notification failed" >&2
        return 1
      fi
      echo "demo: Retry clicked, success notification sent."
      ;;
    dismiss)
      echo "demo: notification dismissed."
      ;;
    *)
      echo "demo: window closed; no changes were made."
      ;;
  esac
}

run_demo_success() {
  if show_success "Demo: CPU power limit applied" \
    "Example: the long-term package power limit is now ${CPU_PL1_WATTS} W. No changes were made." 1; then
    echo "demo: success notification dismissed."
  else
    echo "intel-rapl-mmio-pl1-report: success notification failed" >&2
    return 1
  fi
}

run_success_check() {
  if show_success "CPU power limit applied" \
    "The long-term package power limit is now ${CPU_PL1_WATTS} W." 1; then
    echo "success notification dismissed."
  else
    echo "intel-rapl-mmio-pl1-report: success notification failed" >&2
    return 1
  fi
}

run_notify_success() {
  show_success "CPU power limit applied" \
    "The long-term package power limit is now ${CPU_PL1_WATTS} W."
}

case "${1:-}" in
  ""|--run) run_real ;;
  --check) run_check ;;
  --demo) run_demo ;;
  --demo-success) run_demo_success ;;
  --success-check) run_success_check ;;
  --notify-success) run_notify_success ;;
esac
