#!/usr/bin/env bash
# Preflight and simulation tests for intel-rapl-mmio-pl1; run as root before install.
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mikatech-dev

set -u

SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
COMMON="$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh"
FIX="$SRC_DIR/bin/intel-rapl-mmio-pl1-fix.sh"
REPORT="$SRC_DIR/bin/intel-rapl-mmio-pl1-report.sh"
EDIT="$SRC_DIR/bin/intel-rapl-mmio-pl1-edit.sh"
INSTALL="$SRC_DIR/install.sh"
UNINSTALL="$SRC_DIR/uninstall.sh"
TEST_CONF=${CPU_PL1_TEST_CONF:-$SRC_DIR/config/intel-rapl-mmio-pl1.conf}
TARGET_USER=${TARGET_USER:-${SUDO_USER:-}}
TARGET_UID=${TARGET_UID:-}
if [ -z "$TARGET_UID" ] && [ -n "$TARGET_USER" ]; then
  TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null || true)
fi

# shellcheck source=bin/intel-rapl-mmio-pl1-common.sh
. "$COMMON" || {
  echo "run-tests.sh: common helper not found" >&2
  exit 1
}

PASS=0
FAIL=0
WARN=0
CLEAN_DIRS=()

cleanup() {
  if [ "${#CLEAN_DIRS[@]}" -gt 0 ]; then
    rm -rf -- "${CLEAN_DIRS[@]}"
  fi
}
trap cleanup EXIT

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s: %s\n' "$1" "${2:-failed}" >&2; }
warn() { WARN=$((WARN + 1)); printf 'warn - %s: %s\n' "$1" "${2:-}"; }

mktemp_dir() {
  local d
  d=$(mktemp -d) || return 1
  CLEAN_DIRS+=("$d")
  printf '%s' "$d"
}

make_conf() {
  local file=$1 watts=$2 limit=$3 status=$4 attempts=$5 delay=$6 verify=$7
  local orig=${8:-} enabled=${9:-1} save=${10:-1}
  [ -n "$orig" ] || orig="${limit}.orig"
  cat >"$file" <<EOF
CPU_PL1_ENABLED=$enabled
CPU_PL1_SAVE_ORIGINAL=$save
CPU_PL1_WATTS=$watts
CPU_PL1_FILE=$limit
CPU_PL1_STATUS_FILE=$status
CPU_PL1_ORIGINAL_FILE=$orig
CPU_PL1_ATTEMPTS=$attempts
CPU_PL1_RETRY_DELAY=$delay
CPU_PL1_VERIFY_DELAY=$verify
EOF
}

write_fake_notify_send() {
  local dir=$1
  cat >"$dir/notify-send" <<'EOF'
#!/bin/sh
if [ -n "${FAKE_NOTIFY_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$FAKE_NOTIFY_LOG"
fi
case " $* " in
  *" --help "*)
    printf '%s\n' "--action"
    exit 0
    ;;
esac
if [ -n "${FAKE_NOTIFY_FAIL_SUCCESS:-}" ]; then
  case " $* " in
    *" --wait "*) exit 1 ;;
  esac
fi
if [ -n "${FAKE_NOTIFY_SLEEP_MARKER:-}" ]; then
  case " $* " in
    *" --wait "*)
      : >"$FAKE_NOTIFY_SLEEP_MARKER"
      sleep "${FAKE_NOTIFY_SLEEP_SECONDS:-10}"
      ;;
  esac
fi
case " $* " in
  *" -A "*)
    count_file=${FAKE_NOTIFY_COUNT:-}
    n=0
    if [ -n "$count_file" ] && [ -r "$count_file" ]; then
      n=$(cat "$count_file" 2>/dev/null || echo 0)
    fi
    n=$((n + 1))
    if [ -n "$count_file" ]; then
      printf '%s' "$n" >"$count_file"
    fi
    if [ "$n" -eq 1 ]; then
      printf '%s\n' "${FAKE_NOTIFY_FIRST_ACTION:-retry}"
    else
      printf '%s\n' "${FAKE_NOTIFY_NEXT_ACTION:-dismiss}"
    fi
    ;;
esac
exit "${FAKE_NOTIFY_EXIT:-0}"
EOF
  chmod +x "$dir/notify-send"
}

write_fake_systemctl() {
  local dir=$1
  cat >"$dir/systemctl" <<'EOF'
#!/bin/sh
if [ -n "${FAKE_SYSTEMCTL_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$FAKE_SYSTEMCTL_LOG"
fi
args=" $* "
if [ -n "${FAKE_SYSTEMCTL_SLEEP_MATCH:-}" ]; then
  case "$args" in
    *"$FAKE_SYSTEMCTL_SLEEP_MATCH"*)
      if [ -n "${FAKE_SYSTEMCTL_SLEEP_MARKER:-}" ]; then
        : >"$FAKE_SYSTEMCTL_SLEEP_MARKER"
      fi
      sleep "${FAKE_SYSTEMCTL_SLEEP_SECONDS:-10}"
      ;;
  esac
fi
if [ -n "${FAKE_SYSTEMCTL_FAIL_MATCH:-}" ]; then
  case "$args" in
    *"$FAKE_SYSTEMCTL_FAIL_MATCH"*)
      echo "simulated systemctl failure" >&2
      exit 1
      ;;
  esac
fi
case "$args" in
  *" restart intel-rapl-mmio-pl1.service "*)
    if [ -n "${FAKE_SYSTEMCTL_WRITE_LIMIT:-}" ] && [ -n "${FAKE_LIMIT_FILE:-}" ]; then
      printf '%s\n' "$FAKE_SYSTEMCTL_WRITE_LIMIT" >"$FAKE_LIMIT_FILE"
    fi
    ;;
esac
exit 0
EOF
  chmod +x "$dir/systemctl"
}

write_fake_runuser() {
  local dir=$1
  cat >"$dir/runuser" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  shift 2
fi
if [ "${1:-}" = "--" ]; then
  shift
fi
exec "$@"
EOF
  chmod +x "$dir/runuser"
}

make_unix_socket() {
  local path=$1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$path" 2>/dev/null || return 1
  [ -S "$path" ]
}


run_with_signal() {
  local sig=$1 wait_s=$2 out=$3
  shift 3
  timeout -s "$sig" "$wait_s" "$@" <"${RUN_STDIN:-/dev/null}" >"$out" 2>&1
}

if [ "$(id -u)" -ne 0 ]; then
  echo "run-tests.sh: must be run as root; use sudo ./tests/run-tests.sh" >&2
  exit 1
fi

if [ ! -r "$TEST_CONF" ]; then
  echo "run-tests.sh: config not readable: $TEST_CONF" >&2
  exit 1
fi

EFFECTIVE_TEST_CONF=$TEST_CONF
if [ "$(id -u)" -eq 0 ]; then
  staged_dir=$(mktemp_dir) || exit 1
  EFFECTIVE_TEST_CONF="$staged_dir/config.conf"
  cp -- "$TEST_CONF" "$EFFECTIVE_TEST_CONF" || exit 1
  chmod 0600 "$EFFECTIVE_TEST_CONF"
  chown 0:0 "$EFFECTIVE_TEST_CONF" 2>/dev/null || true
fi

conf_ok=0
if pl1_load_config "$EFFECTIVE_TEST_CONF"; then
  ok "config valid (${CPU_PL1_WATTS} W, ${CPU_PL1_ATTEMPTS} attempts)"
  conf_ok=1
else
  bad "config valid" "check values and permissions in $TEST_CONF"
fi

if [ -d /sys/class/powercap/intel-rapl-mmio:0 ]; then
  ok "hardware: intel-rapl-mmio:0 present"
  if [ -r /sys/class/powercap/intel-rapl-mmio:0/name ]; then
    name=$(cat /sys/class/powercap/intel-rapl-mmio:0/name 2>/dev/null)
    if [ "$name" = "package-0" ]; then
      ok "hardware: MMIO domain is package-0"
    else
      warn "hardware: MMIO domain name" "expected package-0, got ${name:-empty}"
    fi
  fi
else
  bad "hardware: intel-rapl-mmio:0 present" "not found; this fix may not apply to this machine"
fi

if [ "$conf_ok" -eq 1 ]; then
  if [ -r "$CPU_PL1_FILE" ]; then
    ok "hardware: limit knob readable ($CPU_PL1_FILE)"
  else
    bad "hardware: limit knob readable" "$CPU_PL1_FILE not found"
  fi
  if [ -w "$CPU_PL1_FILE" ]; then
    ok "hardware: limit knob writable"
  else
    bad "hardware: limit knob writable" "$CPU_PL1_FILE not writable"
  fi
  max_uw=$(pl1_platform_max_uw) || max_uw=""
  if [ -n "$max_uw" ]; then
    if pl1_watts_fits_max "$CPU_PL1_WATTS" "$max_uw"; then
      ok "hardware: ${CPU_PL1_WATTS} W within platform max $(pl1_fmt_watts_ui "$max_uw")"
    else
      bad "hardware: ${CPU_PL1_WATTS} W within platform max" "max is $(pl1_fmt_watts_ui "$max_uw")"
      conf_ok=0
    fi
  else
    bad "hardware: platform max readable" "$(pl1_platform_max_file) not readable"
  fi
fi

if command -v notify-send >/dev/null 2>&1; then
  ok "libnotify: notify-send found"
  ns_help=$(notify-send --help 2>&1 || true)
  case "$ns_help" in
    *--action*) ok "libnotify: notify-send supports --action" ;;
    *) bad "libnotify: notify-send supports --action" "upgrade libnotify" ;;
  esac
else
  bad "libnotify: notify-send found" "notify-send missing; install libnotify"
fi

if command -v pkaction >/dev/null 2>&1 && \
   pkaction --action-id org.freedesktop.systemd1.manage-units >/dev/null 2>&1; then
  ok "polkit: systemd1 manage-units action available"
elif [ -f /usr/share/polkit-1/actions/org.freedesktop.systemd1.policy ]; then
  ok "polkit: systemd1 policy present"
else
  bad "polkit: systemd1 manage-units action available" "polkit systemd1 policy not found"
fi

if [ -n "$TARGET_UID" ] && [ -S "/run/user/$TARGET_UID/bus" ]; then
  ok "session: user bus present (/run/user/$TARGET_UID/bus)"
else
  warn "session: user bus not found" "login unit must be enabled after login"
fi

for cmd in "${PL1_REQUIRED_COMMANDS[@]}"; do
  if command -v "$cmd" >/dev/null 2>&1; then
    ok "command: $cmd found"
  else
    bad "command: $cmd found" "missing required command"
  fi
done

if bash -n "$COMMON" && bash -n "$FIX" && bash -n "$REPORT" && \
   bash -n "$EDIT" && bash -n "$INSTALL" && bash -n "$UNINSTALL" && \
   bash -n "$SRC_DIR/tests/run-tests.sh"; then
  ok "bash syntax valid"
else
  bad "bash syntax valid" "bash -n failed"
fi

unit_rc=0
unit_out=$(pl1_verify_units "$SRC_DIR" 2>&1) || unit_rc=$?
case "$unit_rc" in
  0) ok "systemd units verify" ;;
  2) warn "systemd units verify" "systemd-analyze not found" ;;
  *) bad "systemd units verify" "${unit_out:-failed}" ;;
esac

t=$(mktemp_dir)
polkit_user=${TARGET_USER:-testuser}
sed "s/@USER@/${polkit_user}/g" "$SRC_DIR/polkit/60-intel-rapl-mmio-pl1.rules.in" \
  >"$t/60-intel-rapl-mmio-pl1.rules"
if grep -q '@USER@' "$t/60-intel-rapl-mmio-pl1.rules"; then
  bad "polkit rule template substitution" "placeholder @USER@ left"
elif ! grep -q "subject.user == \"${polkit_user}\"" "$t/60-intel-rapl-mmio-pl1.rules"; then
  bad "polkit rule template substitution" "user name missing"
else
  ok "polkit rule template substitution"
fi
if command -v node >/dev/null 2>&1; then
  cp "$t/60-intel-rapl-mmio-pl1.rules" "$t/rule.js"
  if node --check "$t/rule.js" >/dev/null 2>&1; then
    ok "polkit rule JavaScript syntax"
  else
    bad "polkit rule JavaScript syntax" "node --check failed"
  fi
fi

# Fix script simulations.
t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1 && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   [ "$(cat "$orig" 2>/dev/null)" = "10500000" ] && \
   grep -q '^OK .*old=10\.5W value=25W changed=1' "$status" 2>/dev/null; then
  ok "fix: applies limit, captures original, verifies readback in watts"
else
  bad "fix: applies limit, captures original, verifies readback in watts" "$(tail -n 3 "$t/out" 2>/dev/null)"
fi
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out2" 2>&1 && \
   grep -q '^OK .*value=25W changed=0' "$status" 2>/dev/null; then
  ok "fix: already-at-limit path writes changed=0"
else
  bad "fix: already-at-limit path writes changed=0" "$(tail -n 2 "$t/out2" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '10500000\n' >"$limit"
printf '12000000\n' >"$orig"
chmod 0600 "$orig"
make_conf "$conf" 25 "$limit" "$status" 2 0 0.1 "$orig" 1 1
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1 && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   [ "$(cat "$orig" 2>/dev/null)" = "10500000" ] && \
   [ -e "${status}.boot-captured" ]; then
  ok "fix: refreshes original limit once per boot before applying target"
else
  bad "fix: refreshes original limit once per boot before applying target" "$(tail -n 2 "$t/out" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"; marker="$t/boot-captured"
printf '10500000\n' >"$limit"
printf '12000000\n' >"$orig"
chmod 0600 "$orig"
: >"$marker"
make_conf "$conf" 25 "$limit" "$status" 2 0 0.1 "$orig" 1 1
if CPU_PL1_CONF="$conf" CPU_PL1_BOOT_MARKER="$marker" "$FIX" >"$t/out" 2>&1 && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   [ "$(cat "$orig" 2>/dev/null)" = "12000000" ]; then
  ok "fix: skips original capture when boot marker exists"
else
  bad "fix: skips original capture when boot marker exists" "$(tail -n 2 "$t/out" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 2 0 0.1 "$orig" 1 0
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1 && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   [ ! -e "$orig" ]; then
  ok "fix: does not capture original when saving is disabled"
else
  bad "fix: does not capture original when saving is disabled" "$(tail -n 2 "$t/out" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 2 0 0.1 "$orig" 0 1
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1 && \
   [ "$(cat "$limit" 2>/dev/null)" = "10500000" ] && \
   [ ! -e "$orig" ] && \
   grep -q '^DISABLED ' "$status" 2>/dev/null; then
  ok "fix: disabled mode leaves limit untouched and writes DISABLED status"
else
  bad "fix: disabled mode leaves limit untouched and writes DISABLED status" "$(cat "$status" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
( sleep 0.4; printf '10500000\n' >"$limit" ) &
bg=$!
make_conf "$conf" 25 "$limit" "$status" 5 0.2 0.05
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1 && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   grep -q '^OK .*attempts=[2-9]' "$status" 2>/dev/null && \
   grep -q 'missing_or_unwritable' "$t/out"; then
  ok "fix: retries when knob appears late"
else
  bad "fix: retries when knob appears late" "$(tail -n 2 "$t/out" 2>/dev/null)"
fi
wait "$bg" 2>/dev/null || true

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 2 0.05 0.3
( while :; do
    [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && printf '10500000\n' >"$limit"
    sleep 0.02
  done ) &
rev=$!
CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1
rc=$?
kill "$rev" 2>/dev/null
wait "$rev" 2>/dev/null || true
if [ "$rc" -ne 0 ] && \
   grep -q '^FAIL .*reason=readback_mismatch:got=10\.5W:wanted=25W' "$status" 2>/dev/null; then
  ok "fix: detects EC revert on readback and retries then fails"
else
  bad "fix: detects EC revert on readback and retries then fails" "$(cat "$status" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/missing-limit"; status="$t/status"; conf="$t/conf"
make_conf "$conf" 25 "$limit" "$status" 2 0 0
if CPU_PL1_CONF="$conf" "$FIX" >"$t/out" 2>&1; then
  bad "fix: fails cleanly when knob missing" "exited 0"
else
  rc=$?
  if [ "$rc" -ne 0 ] && \
     grep -q '^FAIL .*reason=missing_or_unwritable' "$status" 2>/dev/null && \
     grep -q 'FAILED after 2 attempts' "$t/out"; then
    ok "fix: fails cleanly when knob missing"
  else
    bad "fix: fails cleanly when knob missing" "$(cat "$status" 2>/dev/null)"
  fi
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 2 0 0.1
sed -i 's/^CPU_PL1_ATTEMPTS=.*/CPU_PL1_ATTEMPTS=abc/' "$conf"
out=$(CPU_PL1_CONF="$conf" "$FIX" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'CPU_PL1_ATTEMPTS must be a positive integer' && \
   [ "$(cat "$limit")" = "10500000" ]; then
  ok "fix: rejects invalid attempts from config"
else
  bad "fix: rejects invalid attempts from config" "$out"
fi
make_conf "$conf" 25 "$limit" "$status" 2 0 0.1
sed -i 's/^CPU_PL1_RETRY_DELAY=.*/CPU_PL1_RETRY_DELAY=later/' "$conf"
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'CPU_PL1_RETRY_DELAY must be a number'; then
  ok "report: rejects invalid delay from config"
else
  bad "report: rejects invalid delay from config" "$out"
fi

# Report script simulations.
t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf 'OK time=x old=10.5W value=25W changed=1 attempts=1\n' >"$status"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'is 25 W' && \
   ! printf '%s' "$out" | grep -q 'uW'; then
  ok "report --check OK prints watts"
else
  bad "report --check OK prints watts" "$out"
fi

printf '10500000\n' >"$limit"
printf 'FAIL time=x reason=readback_mismatch:got=10.5W:wanted=25W live=10.5W attempts=2\n' >"$status"
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'FAIL' && \
   printf '%s' "$out" | grep -q '10.5 W' && \
   printf '%s' "$out" | grep -q 'expected 25 W' && \
   printf '%s' "$out" | grep -q 'boot service: FAIL'; then
  ok "report --check FAIL explains mismatch and status"
else
  bad "report --check FAIL explains mismatch and status" "$out"
fi

rm -f "$limit" "$status"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'limit file not found'; then
  ok "report --check handles missing knob"
else
  bad "report --check handles missing knob" "$out"
fi

out=$(CPU_PL1_CONF="$t/nope.conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'config file not readable'; then
  ok "report: missing config reports clear error"
else
  bad "report: missing config reports clear error" "$out"
fi

out=$(CPU_PL1_CONF="$t/nope.conf" "$FIX" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'config file not readable'; then
  ok "fix: missing config reports clear error"
else
  bad "fix: missing config reports clear error" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$t/orig" 0 1
write_fake_notify_send "$t"
out=$(PATH="$t:$PATH" FAKE_NOTIFY_LOG="$t/nlog" CPU_PL1_CONF="$conf" "$REPORT" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ ! -e "$t/nlog" ]; then
  ok "report: disabled mode stays silent and does not notify"
else
  bad "report: disabled mode stays silent and does not notify" "$out"
fi
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'DISABLED' && \
   printf '%s' "$out" | grep -q '10.5 W'; then
  ok "report --check reports DISABLED and exits 0"
else
  bad "report --check reports DISABLED and exits 0" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
printf 'FAIL time=x reason=readback_mismatch live=10.5W attempts=2\n' >"$status"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$t/orig" 1 1
write_fake_notify_send "$t"
write_fake_systemctl "$t"
PATH="$t:$PATH" \
  FAKE_NOTIFY_LOG="$t/nlog" FAKE_NOTIFY_COUNT="$t/ncount" \
  FAKE_NOTIFY_FIRST_ACTION=retry \
  FAKE_SYSTEMCTL_LOG="$t/slog" \
  FAKE_SYSTEMCTL_WRITE_LIMIT=25000000 FAKE_LIMIT_FILE="$limit" \
  CPU_PL1_CONF="$conf" "$REPORT" >"$t/out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   grep -q '^restart intel-rapl-mmio-pl1\.service$' "$t/slog" 2>/dev/null && \
   ! grep -q 'no-ask-password' "$t/slog" 2>/dev/null && \
   grep -q 'CPU power limit not applied' "$t/nlog" 2>/dev/null && \
   grep -q -- '-A retry=Retry -A dismiss=Dismiss' "$t/nlog" 2>/dev/null && \
   grep -q 'CPU power limit applied' "$t/nlog" 2>/dev/null && \
   ! grep -q 'Demo:' "$t/nlog" 2>/dev/null; then
  ok "report: real Retry applies limit and shows success notification"
else
  bad "report: real Retry applies limit and shows success notification" "$(cat "$t/out" 2>/dev/null) $(cat "$t/nlog" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
printf 'FAIL time=x reason=readback_mismatch live=10.5W attempts=2\n' >"$status"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$t/orig" 1 1
write_fake_notify_send "$t"
write_fake_systemctl "$t"
PATH="$t:$PATH" \
  FAKE_NOTIFY_LOG="$t/nlog" FAKE_NOTIFY_COUNT="$t/ncount" \
  FAKE_NOTIFY_FIRST_ACTION=retry FAKE_NOTIFY_NEXT_ACTION=dismiss \
  FAKE_SYSTEMCTL_LOG="$t/slog" \
  FAKE_SYSTEMCTL_FAIL_MATCH="restart intel-rapl-mmio-pl1.service" \
  CPU_PL1_CONF="$conf" "$REPORT" >"$t/out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && \
   [ "$(cat "$limit" 2>/dev/null)" = "10500000" ] && \
   grep -q '^restart intel-rapl-mmio-pl1\.service$' "$t/slog" 2>/dev/null && \
   [ "$(grep -c 'CPU power limit not applied' "$t/nlog" 2>/dev/null)" = "2" ] && \
   grep -q 'retry failed: simulated systemctl failure' "$t/nlog" 2>/dev/null; then
  ok "report: failed Retry re-notifies with retry failed reason"
else
  bad "report: failed Retry re-notifies with retry failed reason" "$(cat "$t/out" 2>/dev/null) $(cat "$t/nlog" 2>/dev/null)"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf 'OK time=x old=10.5W value=25W changed=1 attempts=1\n' >"$status"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$t/orig" 1 1
write_fake_notify_send "$t"
write_fake_systemctl "$t"
out=$(PATH="$t:$PATH" FAKE_NOTIFY_LOG="$t/nlog" FAKE_SYSTEMCTL_LOG="$t/slog" \
  CPU_PL1_CONF="$conf" "$REPORT" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && \
   grep -q 'CPU power limit applied' "$t/nlog" 2>/dev/null && \
   [ -e "$status.success-notified" ] && [ ! -e "$t/slog" ]; then
  out=$(PATH="$t:$PATH" FAKE_NOTIFY_LOG="$t/nlog" CPU_PL1_CONF="$conf" "$REPORT" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ "$(grep -c 'CPU power limit applied' "$t/nlog")" = "1" ]; then
    ok "report: boot success notifies once per boot"
  else
    bad "report: boot success notifies once per boot" "$out"
  fi
else
  bad "report: boot success notifies once per boot" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '25000000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
fake="$t/notify-send"
printf '#!/bin/sh\nexit 1\n' >"$fake"
chmod +x "$fake"
out=$(PATH="$t:$PATH" CPU_PL1_CONF="$conf" "$REPORT" --demo 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'notify-send failed' && \
   ! printf '%s' "$out" | grep -q 'dismissed'; then
  ok "demo: reports notify-send failure instead of dismissing"
else
  bad "demo: reports notify-send failure instead of dismissing" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '25000000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
write_fake_notify_send "$t"
out=$(PATH="$t:$PATH" FAKE_NOTIFY_LOG="$t/nlog" FAKE_NOTIFY_COUNT="$t/ncount" \
  FAKE_NOTIFY_FIRST_ACTION=retry CPU_PL1_CONF="$conf" "$REPORT" --demo 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'Retry clicked' && \
   grep -q 'Demo: CPU power limit not applied' "$t/nlog" 2>/dev/null && \
   grep -q 'Demo: CPU power limit applied' "$t/nlog" 2>/dev/null; then
  ok "demo: Retry shows the demo success notification"
else
  bad "demo: Retry shows the demo success notification" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '25000000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
write_fake_notify_send "$t"
out=$(PATH="$t:$PATH" FAKE_NOTIFY_LOG="$t/nlog" CPU_PL1_CONF="$conf" "$REPORT" --success-check 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'success notification dismissed' && \
   grep -q -- '--wait -t 15000' "$t/nlog" 2>/dev/null; then
  ok "report: success check waits for dismissal with 15s timeout"
else
  bad "report: success check waits for dismissal with 15s timeout" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '25000000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
write_fake_notify_send "$t"
out=$(PATH="$t:$PATH" FAKE_NOTIFY_LOG="$t/nlog" FAKE_NOTIFY_FAIL_SUCCESS=1 \
  CPU_PL1_CONF="$conf" "$REPORT" --success-check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'success notification failed'; then
  ok "report: success check reports notify-send failure"
else
  bad "report: success check reports notify-send failure" "$out"
fi

t=$(mktemp_dir)
badconf="$t/bad.conf"
make_conf "$badconf" "abc" "/tmp/x" "/tmp/y" 3 0 0.1
out=$(CPU_PL1_CONF="$badconf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'positive integer'; then
  ok "report: invalid watts in config reports clear error"
else
  bad "report: invalid watts in config reports clear error" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 025 "$limit" "$status" 3 0 0.1
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'positive integer'; then
  ok "config: leading-zero wattage is rejected"
else
  bad "config: leading-zero wattage is rejected" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
sed -i 's/^CPU_PL1_ENABLED=.*/CPU_PL1_ENABLED=yes/' "$conf"
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'CPU_PL1_ENABLED must be 0 or 1'; then
  ok "config: invalid enabled flag is rejected"
else
  bad "config: invalid enabled flag is rejected" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
sed -i 's|^CPU_PL1_FILE=.*|CPU_PL1_FILE=relative/path|' "$conf"
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'CPU_PL1_FILE must be an absolute path'; then
  ok "config: relative limit path is rejected"
else
  bad "config: relative limit path is rejected" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
chmod 0666 "$conf"
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'must not be group/other writable'; then
  ok "config: group/other writable config is refused"
else
  bad "config: group/other writable config is refused" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
if chown 65534:65534 "$conf" 2>/dev/null; then
  out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'not owned by root'; then
    ok "config: root refuses config not owned by root"
  else
    bad "config: root refuses config not owned by root" "$out"
  fi
else
  warn "config: root refuses config not owned by root" "cannot chown in this environment"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; conf="$t/conf"
printf '10500000\n' >"$limit"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1
sed -i '/^CPU_PL1_ORIGINAL_FILE=/d' "$conf"
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'missing CPU_PL1_ORIGINAL_FILE'; then
  ok "config: missing required key is rejected"
else
  bad "config: missing required key is rejected" "$out"
fi

# Edit script simulations.
t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
printf '10500000\n' >"$orig"
chmod 0600 "$orig"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
out=$(CPU_PL1_CONF="$conf" "$EDIT" --show 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'Current MMIO limit' && \
   printf '%s' "$out" | grep -q '25 W' && \
   printf '%s' "$out" | grep -q 'Platform maximum' && \
   printf '%s' "$out" | grep -q '35 W' && \
   printf '%s' "$out" | grep -q 'Original detected' && \
   printf '%s' "$out" | grep -q '10.5 W' && \
   printf '%s' "$out" | grep -q 'Fix enabled'; then
  ok "edit --show prints detected setup in watts"
else
  bad "edit --show prints detected setup in watts" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
printf '10500000\n' >"$orig"
chmod 0600 "$orig"
make_conf "$conf" 25 "$limit" "$status" 7 0 0.1 "$orig" 1 1
printf '# user comment\n' >>"$conf"
write_fake_systemctl "$t"
out=$(PATH="$t:$PATH" FAKE_SYSTEMCTL_LOG="$t/slog" \
  FAKE_SYSTEMCTL_WRITE_LIMIT=30000000 FAKE_LIMIT_FILE="$limit" \
  CPU_PL1_CONF="$conf" "$EDIT" --set 30 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$limit" 2>/dev/null)" = "30000000" ] && \
   grep -q '^CPU_PL1_WATTS=30$' "$conf" && \
   grep -q '^CPU_PL1_ENABLED=1$' "$conf" && \
   grep -q '^CPU_PL1_ATTEMPTS=7$' "$conf" && \
   grep -q '^# user comment$' "$conf" && \
   grep -q '^restart intel-rapl-mmio-pl1\.service$' "$t/slog" 2>/dev/null && \
   printf '%s' "$out" | grep -q '30 W'; then
  ok "edit --set updates config, preserves other edits, restarts service"
else
  bad "edit --set updates config, preserves other edits, restarts service" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
cp "$conf" "$t/conf.before"
out=$(CPU_PL1_CONF="$conf" "$EDIT" --set 40 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'exceeds platform maximum' && \
   printf '%s' "$out" | grep -q '35 W' && \
   [ "$(cat "$limit")" = "25000000" ] && \
   cmp -s "$conf" "$t/conf.before"; then
  ok "edit --set rejects wattage above platform maximum"
else
  bad "edit --set rejects wattage above platform maximum" "$out"
fi
out=$(CPU_PL1_CONF="$conf" "$EDIT" --set abc 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'positive whole number' && \
   cmp -s "$conf" "$t/conf.before"; then
  ok "edit --set rejects non-numeric wattage"
else
  bad "edit --set rejects non-numeric wattage" "$out"
fi
out=$(CPU_PL1_CONF="$conf" "$EDIT" --set 025 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'positive whole number' && \
   cmp -s "$conf" "$t/conf.before"; then
  ok "edit --set rejects leading-zero wattage"
else
  bad "edit --set rejects leading-zero wattage" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
write_fake_systemctl "$t"
out=$(PATH="$t:$PATH" FAKE_SYSTEMCTL_LOG="$t/slog" \
  FAKE_SYSTEMCTL_FAIL_MATCH="restart intel-rapl-mmio-pl1.service" \
  CPU_PL1_CONF="$conf" "$EDIT" --set 30 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'failed to restart intel-rapl-mmio-pl1.service' && \
   grep -q '^CPU_PL1_WATTS=25$' "$conf" && \
   [ "$(cat "$limit" 2>/dev/null)" = "25000000" ] && \
   printf '%s' "$out" | grep -q 'Rollback complete'; then
  ok "edit --set reports service restart failure and rolls back"
else
  bad "edit --set reports service restart failure and rolls back" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
printf '10500000\n' >"$orig"
chmod 0600 "$orig"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
out=$(CPU_PL1_CONF="$conf" "$EDIT" --revert 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$limit" 2>/dev/null)" = "10500000" ] && \
   [ "$(cat "$orig" 2>/dev/null)" = "10500000" ] && \
   grep -q '^CPU_PL1_ENABLED=0$' "$conf" && \
   grep -q '^CPU_PL1_WATTS=25$' "$conf" && \
   grep -q '^DISABLED .*value=10\.5W' "$status" && \
   printf '%s' "$out" | grep -q '10.5 W'; then
  ok "edit --revert restores original, verifies and disables fix"
else
  bad "edit --revert restores original, verifies and disables fix" "$out"
fi
out=$(CPU_PL1_CONF="$conf" "$REPORT" --check 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'DISABLED'; then
  ok "report --check after revert reports DISABLED"
else
  bad "report --check after revert reports DISABLED" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
out=$(CPU_PL1_CONF="$conf" "$EDIT" --revert 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'no original limit saved' && \
   [ "$(cat "$limit")" = "25000000" ] && \
   grep -q '^CPU_PL1_ENABLED=1$' "$conf"; then
  ok "edit --revert explains missing original"
else
  bad "edit --revert explains missing original" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
printf 'garbage\n' >"$orig"
chmod 0600 "$orig"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
out=$(CPU_PL1_CONF="$conf" "$EDIT" --revert 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'invalid or unsafe' && \
   [ "$(cat "$limit")" = "25000000" ] && \
   grep -q '^CPU_PL1_ENABLED=1$' "$conf"; then
  ok "edit --revert rejects malformed stored original"
else
  bad "edit --revert rejects malformed stored original" "$out"
fi
out=$(CPU_PL1_CONF="$conf" "$EDIT" --show 2>&1)
if printf '%s' "$out" | grep -q 'invalid stored value'; then
  ok "edit --show reports invalid stored original"
else
  bad "edit --show reports invalid stored original" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
out=$(printf 'q\n' | CPU_PL1_CONF="$conf" "$EDIT" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'Detected setup' && \
   printf '%s' "$out" | grep -q 'Change limit in watts' && \
   printf '%s' "$out" | grep -q 'Revert to original'; then
  ok "edit interactive mode shows setup and offers edit/revert"
else
  bad "edit interactive mode shows setup and offers edit/revert" "$out"
fi

t=$(mktemp_dir)
limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
printf '25000000\n' >"$limit"
printf '35000000\n' >"$t/constraint_0_max_power_uw"
make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
write_fake_systemctl "$t"
out=$(printf '1\n30\n' | PATH="$t:$PATH" FAKE_SYSTEMCTL_LOG="$t/slog" \
  FAKE_SYSTEMCTL_WRITE_LIMIT=30000000 FAKE_LIMIT_FILE="$limit" \
  CPU_PL1_CONF="$conf" "$EDIT" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$limit" 2>/dev/null)" = "30000000" ] && \
   grep -q '^CPU_PL1_WATTS=30$' "$conf"; then
  ok "edit interactive mode can change the limit"
else
  bad "edit interactive mode can change the limit" "$out"
fi

# Installer error paths.
if [ -n "$TARGET_USER" ] && id "$TARGET_USER" >/dev/null 2>&1 && \
   runuser -u "$TARGET_USER" -- true 2>/dev/null; then
  out=$(runuser -u "$TARGET_USER" -- bash "$INSTALL" --check 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'sudo'; then
    ok "install.sh: non-root run reports clear sudo error"
  else
    bad "install.sh: non-root run reports clear sudo error" "$out"
  fi
else
  warn "install.sh: non-root run test" "cannot switch to TARGET_USER in this environment"
fi

out=$(env -u SUDO_USER bash "$INSTALL" --check 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'not from a root shell'; then
  ok "install.sh: root shell without SUDO_USER reports clear error"
else
  bad "install.sh: root shell without SUDO_USER reports clear error" "$out"
fi

out=$(bash "$INSTALL" --bogus 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unknown option'; then
  ok "install.sh: unknown option reports clear error"
else
  bad "install.sh: unknown option reports clear error" "$out"
fi

if [ -n "$TARGET_USER" ] && id "$TARGET_USER" >/dev/null 2>&1; then
  t=$(mktemp_dir)
  limit="$t/limit"; status="$t/status"; orig="$t/state/original"
  printf '10500000\n' >"$limit"
  printf '35000000\n' >"$t/constraint_0_max_power_uw"
  src_conf="$t/src.conf"
  make_conf "$src_conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
  fakebin="$t/fakebin"
  mkdir -p "$fakebin"
  for c in id dirname getent stat mktemp cp chmod chown systemctl install; do
    ln -s "$(command -v "$c")" "$fakebin/$c"
  done
  out=$(PATH="$fakebin" SUDO_USER="$TARGET_USER" \
    PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
    PL1_SRC_CONF="$src_conf" \
    PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
    PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
    PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
    PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
    /bin/bash "$INSTALL" --yes 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'missing required command: runuser' && \
     ! printf '%s' "$out" | grep -q 'notify-send' && \
     [ ! -e "$t/etc/intel-rapl-mmio-pl1.conf" ]; then
    ok "install.sh: dependency check stops at first missing command before writes"
  else
    bad "install.sh: dependency check stops at first missing command before writes" "$out"
  fi
fi

# Installer isolated install paths.
install_fixture() {
  local t=$1 with_existing=${2:-0}
  limit="$t/limit"; status="$t/status"; orig="$t/state/original"
  printf '10500000\n' >"$limit"
  printf '35000000\n' >"$t/constraint_0_max_power_uw"
  make_conf "$t/src.conf" 25 "$limit" "$status" 7 0 0.1 "$orig" 1 1
  mkdir -p "$t/fakebin" "$t/etc"
  write_fake_runuser "$t/fakebin"
  write_fake_systemctl "$t/fakebin"
  if [ "$with_existing" = 1 ]; then
    mkdir -p "$t/etc"
    make_conf "$t/etc/intel-rapl-mmio-pl1.conf" 25 "$limit" "$status" 7 0 0.1 "$orig" 1 1
    printf '# user edit\n' >>"$t/etc/intel-rapl-mmio-pl1.conf"
  fi
  if ! make_unix_socket "$t/bus"; then
    return 1
  fi
  return 0
}


prepare_uninstall_fixture() {
  local t=$1
  mkdir -p "$t/fakebin" "$t/bin" "$t/home/.config/systemd/user/graphical-session.target.wants" \
    "$t/etc/systemd/system/multi-user.target.wants" "$t/etc/polkit-1/rules.d" \
    "$t/usr/local/bin" "$t/usr/local/lib/intel-rapl-mmio-pl1" \
    "$t/var/lib/intel-rapl-mmio-pl1" "$t/run/user/$TARGET_UID"
  cp "$SRC_DIR/bin/intel-rapl-mmio-pl1-common.sh" "$t/bin/intel-rapl-mmio-pl1-common.sh"
  sed -e "s|/etc/|$t/etc/|g" -e "s|/usr/local/|$t/usr/local/|g" \
    -e "s|/run/|$t/run/|g" -e "s|/var/lib/|$t/var/lib/|g" \
    "$UNINSTALL" >"$t/uninstall.sh"
  chmod +x "$t/uninstall.sh"
  write_fake_runuser "$t/fakebin"
  write_fake_systemctl "$t/fakebin"
  cat >"$t/fakebin/getent" <<EOF
#!/bin/sh
if [ "\$1" = passwd ] && [ "\$2" = "$TARGET_USER" ]; then
  printf '%s\n' "$TARGET_USER:x:$TARGET_UID:$TARGET_UID::$t/home:/bin/bash"
  exit 0
fi
exec /usr/bin/getent "\$@"
EOF
  chmod +x "$t/fakebin/getent"
  printf 'user unit\n' >"$t/home/.config/systemd/user/intel-rapl-mmio-pl1-report.service"
  ln -s ../intel-rapl-mmio-pl1-report.service \
    "$t/home/.config/systemd/user/graphical-session.target.wants/intel-rapl-mmio-pl1-report.service"
  printf 'config\n' >"$t/etc/intel-rapl-mmio-pl1.conf"
  printf 'rule\n' >"$t/etc/polkit-1/rules.d/60-intel-rapl-mmio-pl1.rules"
  printf 'fix\n' >"$t/usr/local/bin/intel-rapl-mmio-pl1-fix.sh"
  printf 'report\n' >"$t/usr/local/bin/intel-rapl-mmio-pl1-report.sh"
  printf 'edit\n' >"$t/usr/local/bin/intel-rapl-mmio-pl1-edit.sh"
  printf 'common\n' >"$t/usr/local/lib/intel-rapl-mmio-pl1/common.sh"
  printf 'original\n' >"$t/var/lib/intel-rapl-mmio-pl1/original-limit-uw"
  printf 'status\n' >"$t/run/intel-rapl-mmio-pl1.status"
  if ! make_unix_socket "$t/run/user/$TARGET_UID/bus"; then
    return 1
  fi
  return 0
}

if [ -n "$TARGET_USER" ] && id "$TARGET_USER" >/dev/null 2>&1 && \
   command -v python3 >/dev/null 2>&1; then
  t=$(mktemp_dir)
  if install_fixture "$t" 0; then
    out=$(env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
      PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
      PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
      PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
      FAKE_SYSTEMCTL_LOG="$t/slog" \
      FAKE_SYSTEMCTL_WRITE_LIMIT=25000000 FAKE_LIMIT_FILE="$t/limit" \
      bash "$INSTALL" --yes 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && \
       [ -x "$t/bin/intel-rapl-mmio-pl1-fix.sh" ] && \
       [ -f "$t/lib/common.sh" ] && \
       [ -x "$t/bin/intel-rapl-mmio-pl1-edit.sh" ] && \
       [ -f "$t/polkit/60-intel-rapl-mmio-pl1.rules" ] && \
       grep -q "subject.user == \"$TARGET_USER\"" "$t/polkit/60-intel-rapl-mmio-pl1.rules" && \
       grep -q '^CPU_PL1_WATTS=25$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       grep -q '^CPU_PL1_SAVE_ORIGINAL=1$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       grep -q '^CPU_PL1_ATTEMPTS=7$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       [ "$(cat "$t/state/original" 2>/dev/null)" = "10500000" ] && \
       grep -q '^restart intel-rapl-mmio-pl1\.service$' "$t/slog" 2>/dev/null && \
       printf '%s' "$out" | grep -q 'Installation complete' && \
       printf '%s' "$out" | grep -q '25 W' && \
       ! printf '%s' "$out" | grep -q 'uW' && \
       ! printf '%s' "$out" | grep -q 'sudo -u'; then
      ok "install.sh: installs files, captures original and prints watts"
    else
      bad "install.sh: installs files, captures original and prints watts" "$out"
    fi
  else
    warn "install.sh: install success test" "cannot create test socket"
  fi

  t=$(mktemp_dir)
  if install_fixture "$t" 1; then
    out=$(printf 'abc\n30\nn\ny\n' | env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
      PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
      PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
      PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
      FAKE_SYSTEMCTL_LOG="$t/slog" \
      FAKE_SYSTEMCTL_WRITE_LIMIT=30000000 FAKE_LIMIT_FILE="$t/limit" \
      bash "$INSTALL" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && \
       grep -q '^CPU_PL1_WATTS=30$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       grep -q '^CPU_PL1_SAVE_ORIGINAL=0$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       grep -q '^CPU_PL1_ATTEMPTS=7$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       grep -q '^# user edit$' "$t/etc/intel-rapl-mmio-pl1.conf" && \
       [ ! -e "$t/state/original" ] && \
       [ "$(cat "$t/limit" 2>/dev/null)" = "30000000" ] && \
       printf '%s' "$out" | grep -q 'Enter a whole number from 1 to 35' && \
       printf '%s' "$out" | grep -q 'Enter desired power limit in watts' && \
       printf '%s' "$out" | grep -q '\[Y/n\]' && \
       printf '%s' "$out" | grep -q 'Install and apply 30 W?' && \
       printf '%s' "$out" | grep -q 'Installation complete'; then
      ok "install.sh: prompts with defaults, validates input, preserves edits, honors save answer"
    else
      bad "install.sh: prompts with defaults, validates input, preserves edits, honors save answer" "$out"
    fi
  else
    warn "install.sh: interactive install test" "cannot create test socket"
  fi

  t=$(mktemp_dir)
  if install_fixture "$t" 1; then
    mkdir -p "$t/state"
    printf '12000000\n' >"$t/state/original"
    chmod 0600 "$t/state/original"
    out=$(printf '\ny\n' | env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
      PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
      PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
      PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
      FAKE_SYSTEMCTL_LOG="$t/slog" \
      FAKE_SYSTEMCTL_WRITE_LIMIT=25000000 FAKE_LIMIT_FILE="$t/limit" \
      bash "$INSTALL" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && \
       [ "$(cat "$t/state/original" 2>/dev/null)" = "12000000" ] && \
       ! printf '%s' "$out" | grep -q 'Save current limit' && \
       ! printf '%s' "$out" | grep -q 'Save original limit on next boot' && \
       printf '%s' "$out" | grep -q '12 W' && \
       printf '%s' "$out" | grep -q 'Installation complete'; then
      ok "install.sh: never overwrites or prompts over an existing original"
    else
      bad "install.sh: never overwrites or prompts over an existing original" "$out"
    fi
  else
    warn "install.sh: existing original test" "cannot create test socket"
  fi

  t=$(mktemp_dir)
  if install_fixture "$t" 0; then
    out=$(env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
      PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
      PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
      PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
      FAKE_SYSTEMCTL_LOG="$t/slog" \
      FAKE_SYSTEMCTL_FAIL_MATCH="restart intel-rapl-mmio-pl1.service" \
      bash "$INSTALL" --yes 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && \
       printf '%s' "$out" | grep -q 'intel-rapl-mmio-pl1.service failed to start' && \
       printf '%s' "$out" | grep -q 'Installation completed with errors'; then
      ok "install.sh: exits nonzero when service start fails"
    else
      bad "install.sh: exits nonzero when service start fails" "$out"
    fi
  else
    warn "install.sh: service failure test" "cannot create test socket"
  fi

  t=$(mktemp_dir)
  if install_fixture "$t" 0; then
    out=$(env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
      PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
      PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
      PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
      FAKE_SYSTEMCTL_LOG="$t/slog" \
      FAKE_SYSTEMCTL_FAIL_MATCH="--user enable" \
      bash "$INSTALL" --yes 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && \
       printf '%s' "$out" | grep -q 'could not enable login unit' && \
       printf '%s' "$out" | grep -q 'Installation completed with errors'; then
      ok "install.sh: exits nonzero when user unit enable fails"
    else
      bad "install.sh: exits nonzero when user unit enable fails" "$out"
    fi
  else
    warn "install.sh: user unit failure test" "cannot create test socket"
  fi

  t=$(mktemp_dir)
  if install_fixture "$t" 0; then
    write_fake_notify_send "$t/fakebin"
    out=$(env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      CPU_PL1_CONF="$t/src.conf" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_USER_BUS="$t/bus" \
      PL1_SKIP_PREFLIGHT_TESTS=1 PL1_SKIP_NOTIFICATION_CHECK=0 \
      FAKE_NOTIFY_FIRST_ACTION=dismiss \
      bash "$INSTALL" --check 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'notification check: ok'; then
      ok "install.sh --check: confirms interactive notification button click"
    else
      bad "install.sh --check: confirms interactive notification button click" "$out"
    fi

    out=$(env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      CPU_PL1_CONF="$t/src.conf" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_USER_BUS="$t/bus" \
      PL1_SKIP_PREFLIGHT_TESTS=1 PL1_SKIP_NOTIFICATION_CHECK=0 \
      FAKE_NOTIFY_FIRST_ACTION=closed \
      bash "$INSTALL" --check 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'notification button was not clicked'; then
      ok "install.sh --check: fails when notification closed without button click"
    else
      bad "install.sh --check: fails when notification closed without button click" "$out"
    fi
  else
    warn "install.sh: notification check test" "cannot create test socket"
  fi

  t=$(mktemp_dir)
  if install_fixture "$t" 0; then
    write_fake_notify_send "$t/fakebin"
    out=$(printf '\n\ny\n' | env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
      CPU_PL1_CONF="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
      PL1_SRC_CONF="$t/src.conf" \
      PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
      PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
      PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
      PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
      PL1_SKIP_NOTIFICATION_CHECK=0 \
      FAKE_NOTIFY_FAIL_SUCCESS=1 FAKE_SYSTEMCTL_LOG="$t/slog" \
      bash "$INSTALL" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && \
       printf '%s' "$out" | grep -q 'success notification check failed' && \
       printf '%s' "$out" | grep -q 'Rolling back installation' && \
       grep -q 'disable --now intel-rapl-mmio-pl1.service' "$t/slog" && \
       grep -q -- '--user disable --now intel-rapl-mmio-pl1-report.service' "$t/slog" && \
       [ ! -e "$t/etc/intel-rapl-mmio-pl1.conf" ] && \
       [ ! -e "$t/bin/intel-rapl-mmio-pl1-fix.sh" ] && \
       [ ! -e "$t/lib" ] && \
       [ ! -e "$t/systemd/intel-rapl-mmio-pl1.service" ] && \
       [ ! -e "$t/polkit/60-intel-rapl-mmio-pl1.rules" ] && \
       [ ! -e "$t/user-units/intel-rapl-mmio-pl1-report.service" ] && \
       [ ! -e "$t/state" ] && \
       [ "$(cat "$t/limit" 2>/dev/null)" = "10500000" ]; then
      ok "install.sh: notification failure rolls back installed files and limit"
    else
      bad "install.sh: notification failure rolls back installed files and limit" "$out"
    fi
  else
    warn "install.sh: notification rollback test" "cannot create test socket"
  fi

  for sig in INT TERM HUP QUIT; do
    t=$(mktemp_dir)
    if install_fixture "$t" 0; then
      write_fake_notify_send "$t/fakebin"
      printf '\n\ny\n' >"$t/in"
      RUN_STDIN="$t/in" run_with_signal "$sig" 1 "$t/out" env PATH="$t/fakebin:$PATH" SUDO_USER="$TARGET_USER" \
        CPU_PL1_CONF="$t/etc/intel-rapl-mmio-pl1.conf" \
        PL1_CONF_PATH="$t/etc/intel-rapl-mmio-pl1.conf" \
        PL1_SRC_CONF="$t/src.conf" \
        PL1_BIN_DIR="$t/bin" PL1_LIB_DIR="$t/lib" \
        PL1_SYSTEMD_DIR="$t/systemd" PL1_POLKIT_DIR="$t/polkit" \
        PL1_USER_UNIT_DIR="$t/user-units" PL1_USER_BUS="$t/bus" \
        PL1_INSTALL_SKIP_CHOWN=1 PL1_SKIP_PREFLIGHT_TESTS=1 \
        PL1_SKIP_NOTIFICATION_CHECK=0 \
        FAKE_NOTIFY_SLEEP_MARKER="$t/notify.started" FAKE_NOTIFY_SLEEP_SECONDS=2 \
        FAKE_SYSTEMCTL_LOG="$t/slog" \
        bash "$INSTALL"
      rc=$?
      out=$(cat "$t/out")
      if [ -e "$t/notify.started" ] && [ "$rc" -ne 0 ] && \
         printf '%s' "$out" | grep -q 'Rolling back installation' && \
         grep -q 'disable --now intel-rapl-mmio-pl1.service' "$t/slog" && \
         grep -q -- '--user disable --now intel-rapl-mmio-pl1-report.service' "$t/slog" && \
         [ ! -e "$t/etc/intel-rapl-mmio-pl1.conf" ] && \
         [ ! -e "$t/bin/intel-rapl-mmio-pl1-fix.sh" ] && \
         [ ! -e "$t/systemd/intel-rapl-mmio-pl1.service" ] && \
         [ ! -e "$t/state" ] && \
         [ "$(cat "$t/limit" 2>/dev/null)" = "10500000" ]; then
        ok "install.sh: SIG$sig rolls back installed files and limit"
      else
        bad "install.sh: SIG$sig rolls back installed files and limit" "rc=$rc $out"
      fi
    else
      warn "install.sh: $sig interrupt rollback test" "cannot create test socket"
    fi
  done

  for sig in INT TERM HUP QUIT; do
    t=$(mktemp_dir)
    limit="$t/limit"; status="$t/status"; orig="$t/original"; conf="$t/conf"
    printf '25000000\n' >"$limit"
    printf '35000000\n' >"$t/constraint_0_max_power_uw"
    make_conf "$conf" 25 "$limit" "$status" 3 0 0.1 "$orig" 1 1
    cp "$conf" "$t/conf.before"
    write_fake_systemctl "$t"
    run_with_signal "$sig" 1 "$t/out" env PATH="$t:$PATH" FAKE_SYSTEMCTL_LOG="$t/slog" \
      FAKE_SYSTEMCTL_SLEEP_MATCH="restart intel-rapl-mmio-pl1.service" \
      FAKE_SYSTEMCTL_SLEEP_MARKER="$t/restart.started" FAKE_SYSTEMCTL_SLEEP_SECONDS=2 \
      FAKE_SYSTEMCTL_WRITE_LIMIT=30000000 FAKE_LIMIT_FILE="$limit" \
      CPU_PL1_CONF="$conf" "$EDIT" --set 30
    rc=$?
    out=$(cat "$t/out")
    if [ -e "$t/restart.started" ] && [ "$rc" -ne 0 ] && \
       printf '%s' "$out" | grep -q 'Rolling back changes' && \
       [ "$(grep -c '^restart intel-rapl-mmio-pl1.service$' "$t/slog" 2>/dev/null)" -ge 2 ] && \
       cmp -s "$conf" "$t/conf.before" && \
       [ "$(cat "$limit" 2>/dev/null)" = "25000000" ]; then
      ok "edit --set: SIG$sig restores config and live limit"
    else
      bad "edit --set: SIG$sig restores config and live limit" "rc=$rc $out"
    fi
  done

  for sig in INT TERM HUP QUIT; do
    t=$(mktemp_dir)
    if prepare_uninstall_fixture "$t"; then
      unit="$t/home/.config/systemd/user/intel-rapl-mmio-pl1-report.service"
      cp "$unit" "$t/unit.before"
      run_with_signal "$sig" 1 "$t/out" env PATH="$t/fakebin:$PATH" \
        SUDO_USER="$TARGET_USER" \
        FAKE_SYSTEMCTL_SLEEP_MATCH="disable --now intel-rapl-mmio-pl1.service" \
        FAKE_SYSTEMCTL_SLEEP_MARKER="$t/disable.started" FAKE_SYSTEMCTL_SLEEP_SECONDS=2 \
        FAKE_SYSTEMCTL_LOG="$t/slog" \
        bash "$t/uninstall.sh"
      rc=$?
      out=$(cat "$t/out")
      if [ -e "$t/disable.started" ] && [ "$rc" -ne 0 ] && \
         printf '%s' "$out" | grep -q 'Rolling back uninstall' && \
         grep -q '^start intel-rapl-mmio-pl1.service$' "$t/slog" && \
         grep -q -- '^--user start intel-rapl-mmio-pl1-report.service$' "$t/slog" && \
         cmp -s "$unit" "$t/unit.before" && \
         [ -f "$t/etc/intel-rapl-mmio-pl1.conf" ] && \
         [ -f "$t/etc/polkit-1/rules.d/60-intel-rapl-mmio-pl1.rules" ] && \
         [ -f "$t/usr/local/bin/intel-rapl-mmio-pl1-fix.sh" ] && \
         [ -f "$t/usr/local/lib/intel-rapl-mmio-pl1/common.sh" ] && \
         [ -f "$t/var/lib/intel-rapl-mmio-pl1/original-limit-uw" ] && \
         [ -f "$t/run/intel-rapl-mmio-pl1.status" ]; then
        ok "uninstall.sh: SIG$sig restores removed files and units"
      else
        bad "uninstall.sh: SIG$sig restores removed files and units" "rc=$rc $out"
      fi
    else
      warn "uninstall.sh: $sig rollback test" "cannot create test fixture"
    fi
  done
else
  warn "install.sh: isolated install tests" "need TARGET_USER, runuser and python3"
fi

printf '\n%d passed, %d failed, %d warnings\n' "$PASS" "$FAIL" "$WARN"
[ "$FAIL" -eq 0 ]
