# shellcheck shell=bash
# Shared config, validation, formatting and state helpers.
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mikatech-dev

PL1_REQUIRED_COMMANDS=(systemctl install runuser getent stat awk sed mktemp cp chmod chown seq date sleep tr cut head)

pl1_is_uint() {
  [[ "${1:-}" =~ ^(0|[1-9][0-9]*)$ ]]
}

pl1_is_num() {
  [[ "${1:-}" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

pl1_fmt_watts() {
  case "${1:-}" in
    ''|*[!0-9]*)
      printf '%s' "${1:-unknown}"
      ;;
    *)
      LC_ALL=C awk -v u="$1" 'BEGIN {
        w = u / 1000000
        if (w == int(w)) printf "%dW", w
        else printf "%.1fW", w
      }'
      ;;
  esac
}

pl1_fmt_watts_ui() {
  local s
  s=$(pl1_fmt_watts "${1:-}")
  case "$s" in
    *W) printf '%s W' "${s%W}" ;;
    *) printf '%s' "$s" ;;
  esac
}

pl1_resolve_config() {
  local script_dir=$1 repo=/etc/intel-rapl-mmio-pl1.conf
  if [ -n "${CPU_PL1_CONF:-}" ]; then
    printf '%s' "$CPU_PL1_CONF"
    return 0
  fi
  if [ -e "$repo" ] || [ -L "$repo" ]; then
    printf '%s' "$repo"
    return 0
  fi
  repo="$script_dir/../config/intel-rapl-mmio-pl1.conf"
  if [ -r "$repo" ]; then
    printf '%s' "$repo"
    return 0
  fi
  printf '%s' /etc/intel-rapl-mmio-pl1.conf
}

pl1_check_config_file() {
  local f=$1 mode uid mode_num
  if [ -L "$f" ]; then
    echo "config file must not be a symlink: $f" >&2
    return 1
  fi
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    echo "config file not readable: $f" >&2
    return 1
  fi
  uid=$(stat -c %u -- "$f" 2>/dev/null) || {
    echo "config file not readable: $f" >&2
    return 1
  }
  mode=$(stat -c %a -- "$f" 2>/dev/null) || {
    echo "config file not readable: $f" >&2
    return 1
  }
  if [ "$(id -u)" -eq 0 ]; then
    if [ "$uid" -ne 0 ]; then
      echo "root refuses to source config not owned by root: $f (uid $uid)" >&2
      return 1
    fi
  elif [ "$uid" -ne 0 ] && [ "$uid" -ne "$(id -u)" ]; then
    echo "config must be owned by root or the current user: $f (uid $uid)" >&2
    return 1
  fi
  mode_num=$((8#$mode))
  if [ $((mode_num & 8#022)) -ne 0 ]; then
    echo "config file must not be group/other writable: $f (mode $mode)" >&2
    return 1
  fi
  return 0
}

pl1_load_config() {
  local conf=$1 var val
  pl1_check_config_file "$conf" || return 1
  unset CPU_PL1_ENABLED CPU_PL1_SAVE_ORIGINAL CPU_PL1_WATTS \
    CPU_PL1_FILE CPU_PL1_STATUS_FILE CPU_PL1_ORIGINAL_FILE \
    CPU_PL1_ATTEMPTS CPU_PL1_RETRY_DELAY CPU_PL1_VERIFY_DELAY
  # shellcheck source=/dev/null
  . "$conf" || {
    echo "failed to load config: $conf" >&2
    return 1
  }
  for var in CPU_PL1_ENABLED CPU_PL1_SAVE_ORIGINAL CPU_PL1_WATTS \
             CPU_PL1_FILE CPU_PL1_STATUS_FILE CPU_PL1_ORIGINAL_FILE \
             CPU_PL1_ATTEMPTS CPU_PL1_RETRY_DELAY CPU_PL1_VERIFY_DELAY; do
    if [ -z "${!var:-}" ]; then
      echo "missing $var in $conf" >&2
      return 1
    fi
  done
  if ! pl1_is_uint "$CPU_PL1_WATTS"; then
    echo "CPU_PL1_WATTS must be a positive integer" >&2
    return 1
  fi
  if [ "${#CPU_PL1_WATTS}" -gt 9 ]; then
    echo "CPU_PL1_WATTS is too large" >&2
    return 1
  fi
  if [ "$CPU_PL1_WATTS" -eq 0 ]; then
    echo "CPU_PL1_WATTS must be a positive integer" >&2
    return 1
  fi
  if ! pl1_is_uint "$CPU_PL1_ATTEMPTS"; then
    echo "CPU_PL1_ATTEMPTS must be a positive integer" >&2
    return 1
  fi
  if [ "${#CPU_PL1_ATTEMPTS}" -gt 6 ]; then
    echo "CPU_PL1_ATTEMPTS is too large" >&2
    return 1
  fi
  if [ "$CPU_PL1_ATTEMPTS" -eq 0 ]; then
    echo "CPU_PL1_ATTEMPTS must be a positive integer" >&2
    return 1
  fi
  if ! pl1_is_num "$CPU_PL1_RETRY_DELAY"; then
    echo "CPU_PL1_RETRY_DELAY must be a number" >&2
    return 1
  fi
  if [ "${#CPU_PL1_RETRY_DELAY}" -gt 12 ]; then
    echo "CPU_PL1_RETRY_DELAY is too large" >&2
    return 1
  fi
  if ! pl1_is_num "$CPU_PL1_VERIFY_DELAY"; then
    echo "CPU_PL1_VERIFY_DELAY must be a number" >&2
    return 1
  fi
  if [ "${#CPU_PL1_VERIFY_DELAY}" -gt 12 ]; then
    echo "CPU_PL1_VERIFY_DELAY is too large" >&2
    return 1
  fi
  case "$CPU_PL1_ENABLED" in
    0|1) ;;
    *) echo "CPU_PL1_ENABLED must be 0 or 1" >&2; return 1 ;;
  esac
  case "$CPU_PL1_SAVE_ORIGINAL" in
    0|1) ;;
    *) echo "CPU_PL1_SAVE_ORIGINAL must be 0 or 1" >&2; return 1 ;;
  esac
  for var in CPU_PL1_FILE CPU_PL1_STATUS_FILE CPU_PL1_ORIGINAL_FILE; do
    val=${!var}
    case "$val" in
      /*) ;;
      *) echo "$var must be an absolute path" >&2; return 1 ;;
    esac
  done
  return 0
}

pl1_platform_max_file() {
  case "${CPU_PL1_FILE:-}" in
    */*) printf '%s/constraint_0_max_power_uw' "${CPU_PL1_FILE%/*}" ;;
    *) printf 'constraint_0_max_power_uw' ;;
  esac
}

pl1_platform_max_uw() {
  local f m
  f=$(pl1_platform_max_file)
  [ -r "$f" ] || return 1
  m=$(cat -- "$f" 2>/dev/null) || return 1
  pl1_is_uint "$m" || return 1
  [ "${#m}" -le 18 ] || return 1
  [ "$m" -gt 0 ] || return 1
  printf '%s' "$m"
}

pl1_watts_fits_max() {
  local w=$1 max=$2
  pl1_is_uint "$w" && pl1_is_uint "$max" || return 1
  LC_ALL=C awk -v w="$w" -v m="$max" 'BEGIN { exit !(w * 1000000 <= m) }'
}

pl1_read_live() {
  local v
  [ -r "${CPU_PL1_FILE:-}" ] || return 1
  v=$(cat -- "$CPU_PL1_FILE" 2>/dev/null) || return 1
  pl1_is_uint "$v" || return 1
  [ "${#v}" -le 18 ] || return 1
  printf '%s' "$v"
}

pl1_restore_live() {
  local want=$1 attempt live
  [ -n "$want" ] || return 0
  for ((attempt = 1; attempt <= ${CPU_PL1_ATTEMPTS:-10}; attempt++)); do
    if printf '%s\n' "$want" >"${CPU_PL1_FILE:-}" 2>/dev/null; then
      sleep "${CPU_PL1_VERIFY_DELAY:-0}"
      live=$(pl1_read_live) || live=""
      [ "$live" = "$want" ] && return 0
    fi
    sleep "${CPU_PL1_RETRY_DELAY:-0}"
  done
  return 1
}

pl1_write_status() {
  local line=$1 file=$2 tmp dir=${2%/*}
  if [ -z "$file" ]; then
    return 1
  fi
  if [ -n "$dir" ] && [ "$dir" != "$file" ] && [ ! -d "$dir" ]; then
    mkdir -p -- "$dir" 2>/dev/null || return 1
  fi
  tmp=$(mktemp "${file}.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$line" >"$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 0644 -- "$tmp" 2>/dev/null || true
  if [ "$(id -u)" -eq 0 ]; then
    chown 0:0 -- "$tmp" 2>/dev/null || true
  fi
  if ! mv -f -- "$tmp" "$file" 2>/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  return 0
}

pl1_get_original() {
  local f=${CPU_PL1_ORIGINAL_FILE:-} uid mode val
  [ -n "$f" ] || return 3
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    return 2
  fi
  if [ -L "$f" ] || [ ! -f "$f" ] || [ ! -r "$f" ]; then
    return 3
  fi
  uid=$(stat -c %u -- "$f" 2>/dev/null) || return 3
  mode=$(stat -c %a -- "$f" 2>/dev/null) || return 3
  if [ "$(id -u)" -eq 0 ]; then
    [ "$uid" -eq 0 ] || return 3
    if [ $((8#$mode & 8#022)) -ne 0 ]; then
      return 3
    fi
  fi
  val=$(cat -- "$f" 2>/dev/null) || return 3
  pl1_is_uint "$val" || return 3
  [ "${#val}" -le 18 ] || return 3
  [ "$val" -gt 0 ] || return 3
  printf '%s' "$val"
}

pl1_check_state_permissions() {
  local orig=${CPU_PL1_ORIGINAL_FILE:-} dir parent uid mode rc
  if [ -z "$orig" ]; then
    echo "CPU_PL1_ORIGINAL_FILE is not set" >&2
    return 1
  fi
  case "$orig" in
    /*) ;;
    *) echo "CPU_PL1_ORIGINAL_FILE must be an absolute path" >&2; return 1 ;;
  esac
  dir=${orig%/*}
  if [ -z "$dir" ] || [ "$dir" = "$orig" ]; then
    echo "invalid original limit path: $orig" >&2
    return 1
  fi
  if [ "$(id -u)" -eq 0 ]; then
    if [ -L "$dir" ]; then
      echo "state directory must not be a symlink: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      uid=$(stat -c %u -- "$dir" 2>/dev/null) || return 1
      mode=$(stat -c %a -- "$dir" 2>/dev/null) || return 1
      if [ "$uid" -ne 0 ]; then
        echo "state directory must be owned by root: $dir (uid $uid)" >&2
        return 1
      fi
      if [ $((8#$mode & 8#022)) -ne 0 ]; then
        echo "state directory must not be group/other writable: $dir (mode $mode)" >&2
        return 1
      fi
    elif [ -e "$dir" ]; then
      echo "state path is not a directory: $dir" >&2
      return 1
    else
      parent=$dir
      while [ "$parent" != "/" ] && [ ! -e "$parent" ]; do
        parent=${parent%/*}
        [ -n "$parent" ] || parent=/
      done
      if [ ! -d "$parent" ]; then
        echo "state directory parent not found: $dir" >&2
        return 1
      fi
      uid=$(stat -c %u -- "$parent" 2>/dev/null) || return 1
      mode=$(stat -c %a -- "$parent" 2>/dev/null) || return 1
      if [ "$uid" -ne 0 ]; then
        echo "state directory parent must be owned by root: $parent (uid $uid)" >&2
        return 1
      fi
      if [ $((8#$mode & 8#022)) -ne 0 ]; then
        echo "state directory parent must not be group/other writable: $parent (mode $mode)" >&2
        return 1
      fi
    fi
  fi
  if [ -e "$orig" ] || [ -L "$orig" ]; then
    rc=0
    pl1_get_original >/dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "original limit file is invalid or unsafe: $orig" >&2
      return 1
    fi
  fi
  return 0
}

pl1_capture_original() {
  local value=$1 force=${2:-0} dest=${CPU_PL1_ORIGINAL_FILE:-} dir tmp uid mode
  pl1_is_uint "$value" && [ "${#value}" -le 18 ] && [ "$value" -gt 0 ] || {
    echo "invalid original limit value: ${value:-empty}" >&2
    return 1
  }
  [ -n "$dest" ] || {
    echo "CPU_PL1_ORIGINAL_FILE is not set" >&2
    return 1
  }
  case "$dest" in
    /*) ;;
    *) echo "CPU_PL1_ORIGINAL_FILE must be an absolute path" >&2; return 1 ;;
  esac
  if [ -L "$dest" ] || { [ "$force" != 1 ] && [ -e "$dest" ]; }; then
    echo "original limit file already exists: $dest" >&2
    return 1
  fi
  dir=${dest%/*}
  if [ "$dir" = "$dest" ] || [ -z "$dir" ]; then
    echo "invalid original limit path: $dest" >&2
    return 1
  fi
  if [ -L "$dir" ]; then
    echo "state directory must not be a symlink: $dir" >&2
    return 1
  fi
  if [ ! -d "$dir" ]; then
    mkdir -m 0700 -p -- "$dir" 2>/dev/null || {
      echo "cannot create state directory: $dir" >&2
      return 1
    }
    chmod 0700 -- "$dir" 2>/dev/null || true
  fi
  if [ "$(id -u)" -eq 0 ]; then
    uid=$(stat -c %u -- "$dir" 2>/dev/null) || return 1
    mode=$(stat -c %a -- "$dir" 2>/dev/null) || return 1
    if [ "$uid" -ne 0 ] || [ $((8#$mode & 8#022)) -ne 0 ]; then
      echo "state directory is not safe: $dir" >&2
      return 1
    fi
  fi
  tmp=$(umask 077; mktemp -- "${dir}/.original.XXXXXX" 2>/dev/null) || {
    echo "cannot create temporary file in $dir" >&2
    return 1
  }
  if ! printf '%s\n' "$value" >"$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    echo "cannot write original limit: $dest" >&2
    return 1
  fi
  chmod 0600 -- "$tmp" 2>/dev/null || true
  if [ "$(id -u)" -eq 0 ]; then
    chown 0:0 -- "$tmp" 2>/dev/null || true
  fi
  if [ -L "$dest" ] || { [ "$force" != 1 ] && [ -e "$dest" ]; }; then
    rm -f -- "$tmp"
    echo "original limit file already exists: $dest" >&2
    return 1
  fi
  if [ "$force" = 1 ]; then
    if ! mv -f -- "$tmp" "$dest" 2>/dev/null; then
      rm -f -- "$tmp"
      echo "cannot save original limit: $dest" >&2
      return 1
    fi
  elif ! mv -n -- "$tmp" "$dest" 2>/dev/null; then
    rm -f -- "$tmp"
    echo "cannot save original limit: $dest" >&2
    return 1
  fi
  if [ -e "$tmp" ] || [ ! -f "$dest" ]; then
    rm -f -- "$tmp"
    echo "cannot save original limit: $dest" >&2
    return 1
  fi
  if [ "$(cat -- "$dest" 2>/dev/null)" != "$value" ]; then
    echo "saved original limit did not verify: $dest" >&2
    return 1
  fi
  return 0
}

pl1_write_config() {
  local src=$1 dst=$2 watts=$3 enabled=$4 save=$5 dir tmp
  pl1_is_uint "$watts" && [ "${#watts}" -le 9 ] && [ "$watts" -gt 0 ] || {
    echo "invalid target wattage: ${watts:-empty}" >&2
    return 1
  }
  case "$enabled" in 0|1) ;; *) echo "invalid enabled flag: $enabled" >&2; return 1 ;; esac
  case "$save" in 0|1) ;; *) echo "invalid save flag: $save" >&2; return 1 ;; esac
  [ -f "$src" ] || {
    echo "config template not found: $src" >&2
    return 1
  }
  [ -n "$dst" ] || {
    echo "config destination is empty" >&2
    return 1
  }
  dir=${dst%/*}
  if [ -n "$dir" ] && [ "$dir" != "$dst" ] && [ ! -d "$dir" ]; then
    mkdir -p -- "$dir" 2>/dev/null || {
      echo "cannot create config directory: $dir" >&2
      return 1
    }
  fi
  tmp=$(mktemp -- "${dst}.tmp.XXXXXX" 2>/dev/null) || {
    echo "cannot create temporary config file for $dst" >&2
    return 1
  }
  if ! LC_ALL=C awk -v watts="$watts" -v enabled="$enabled" -v save="$save" '
    BEGIN { w = 0; e = 0; s = 0 }
    /^CPU_PL1_WATTS=/ { print "CPU_PL1_WATTS=" watts; w = 1; next }
    /^CPU_PL1_ENABLED=/ { print "CPU_PL1_ENABLED=" enabled; e = 1; next }
    /^CPU_PL1_SAVE_ORIGINAL=/ { print "CPU_PL1_SAVE_ORIGINAL=" save; s = 1; next }
    { print }
    END { if (!w || !e || !s) exit 2 }
  ' "$src" >"$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    echo "config is missing required keys (CPU_PL1_WATTS, CPU_PL1_ENABLED, CPU_PL1_SAVE_ORIGINAL): $src" >&2
    return 1
  fi
  chmod 0644 -- "$tmp" 2>/dev/null || {
    rm -f -- "$tmp"
    return 1
  }
  if [ "$(id -u)" -eq 0 ]; then
    chown 0:0 -- "$tmp" 2>/dev/null || true
  fi
  if ! mv -f -- "$tmp" "$dst" 2>/dev/null; then
    rm -f -- "$tmp"
    echo "cannot install config: $dst" >&2
    return 1
  fi
  return 0
}

pl1_show_setup() {
  local target=$1 label=${2:-} live max orig rc live_text max_text orig_text target_text
  if live=$(pl1_read_live); then
    live_text=$(pl1_fmt_watts_ui "$live")
  else
    live_text="unavailable"
  fi
  if max=$(pl1_platform_max_uw); then
    max_text=$(pl1_fmt_watts_ui "$max")
  else
    max_text="unavailable"
  fi
  rc=0
  orig=$(pl1_get_original) || rc=$?
  case "$rc" in
    0) orig_text=$(pl1_fmt_watts_ui "$orig") ;;
    2)
      if [ "${CPU_PL1_SAVE_ORIGINAL:-0}" = 1 ]; then
        orig_text="not captured yet"
      else
        orig_text="not saved (capture disabled)"
      fi
      ;;
    *) orig_text="invalid stored value" ;;
  esac
  if [ -n "$label" ]; then
    target_text="${target} W ${label}"
  else
    target_text="${target} W"
  fi
  printf 'Detected setup:\n'
  printf '  Current MMIO limit : %s\n' "$live_text"
  printf '  Platform maximum   : %s\n' "$max_text"
  printf '  Configured target  : %s\n' "$target_text"
  printf '  Original detected  : %s\n' "$orig_text"
  printf '  Fix enabled        : %s\n' \
    "$([ "${CPU_PL1_ENABLED:-0}" = 1 ] && echo yes || echo no)"
}

pl1_prompt_watts() {
  local def=$1 max_uw=$2 input max_w
  max_w=$((max_uw / 1000000))
  if [ "$max_w" -lt 1 ]; then
    printf 'The platform maximum is below 1 W, so no whole-watt limit can be applied.\n' >&2
    return 1
  fi
  while :; do
    printf 'Enter desired power limit in watts (1-%s, default %s): ' "$max_w" "$def"
    if ! IFS= read -r input; then
      printf '\n'
      return 1
    fi
    while [[ "$input" == [[:space:]]* ]]; do input=${input#?}; done
    while [[ "$input" == *[[:space:]] ]]; do input=${input%?}; done
    [ -n "$input" ] || input=$def
    if ! pl1_is_uint "$input" || [ "${#input}" -gt 9 ] || [ "$input" -eq 0 ]; then
      printf 'Enter a whole number from 1 to %s.\n' "$max_w"
      continue
    fi
    if ! pl1_watts_fits_max "$input" "$max_uw"; then
      printf 'Maximum is %s. Enter a whole number from 1 to %s.\n' \
        "$(pl1_fmt_watts_ui "$max_uw")" "$max_w"
      continue
    fi
    PL1_REPLY=$input
    return 0
  done
}

pl1_prompt_yes_no() {
  local question=$1 def=${2:-n} input answer hint
  if [ "$def" = y ]; then
    hint="Y/n"
  else
    hint="y/N"
  fi
  while :; do
    printf '%s [%s]: ' "$question" "$hint"
    if ! IFS= read -r input; then
      printf '\n'
      return 1
    fi
    case "$input" in
      '') answer=$def ;;
      y|Y|yes|YES) answer=y ;;
      n|N|no|NO) answer=n ;;
      *)
        printf 'Enter y or n.\n'
        continue
        ;;
    esac
    PL1_REPLY=$answer
    return 0
  done
}

pl1_verify_units() {
  local src_dir=$1 t fix report out rc
  command -v systemd-analyze >/dev/null 2>&1 || return 2
  t=$(mktemp -d) || return 1
  fix="$src_dir/bin/intel-rapl-mmio-pl1-fix.sh"
  report="$src_dir/bin/intel-rapl-mmio-pl1-report.sh"
  sed "s|/usr/local/bin/intel-rapl-mmio-pl1-fix.sh|$fix|" \
    "$src_dir/systemd/intel-rapl-mmio-pl1.service" >"$t/intel-rapl-mmio-pl1.service"
  sed "s|/usr/local/bin/intel-rapl-mmio-pl1-report.sh|$report|" \
    "$src_dir/systemd/intel-rapl-mmio-pl1-report.service" >"$t/intel-rapl-mmio-pl1-report.service"
  out=$(systemd-analyze verify "$t/intel-rapl-mmio-pl1.service" "$t/intel-rapl-mmio-pl1-report.service" 2>&1)
  rc=$?
  rm -rf -- "$t"
  if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    return 0
  fi
  printf '%s\n' "${out:-systemd-analyze verify exited $rc}" >&2
  return 1
}

PL1_TX_DIR=""
PL1_TX_BACKED=()
PL1_TX_CREATED=()

pl1_tx_begin() {
  [ -n "$PL1_TX_DIR" ] && return 0
  PL1_TX_DIR=$(mktemp -d) || return 1
  PL1_TX_BACKED=()
  PL1_TX_CREATED=()
  return 0
}

pl1_tx_save() {
  local path=$1 base
  [ -n "$PL1_TX_DIR" ] || return 1
  if [ -e "$path" ] || [ -L "$path" ]; then
    base=$(printf '%s' "$path" | tr '/' '_')
    cp -a -- "$path" "$PL1_TX_DIR/$base" || return 1
    PL1_TX_BACKED+=("$path:$base")
  else
    PL1_TX_CREATED+=("$path")
  fi
  return 0
}

pl1_tx_rollback() {
  local entry path base
  [ -n "$PL1_TX_DIR" ] || return 0
  for entry in "${PL1_TX_BACKED[@]}"; do
    path=${entry%:*}
    base=${entry##*:}
    if [ -e "$PL1_TX_DIR/$base" ] || [ -L "$PL1_TX_DIR/$base" ]; then
      rm -rf -- "$path" 2>/dev/null || true
      mkdir -p -- "$(dirname "$path")" 2>/dev/null || true
      cp -a -- "$PL1_TX_DIR/$base" "$path" 2>/dev/null || true
    fi
  done
  for path in "${PL1_TX_CREATED[@]}"; do
    [ -n "$path" ] && rm -rf -- "$path" 2>/dev/null || true
  done
  rm -rf -- "$PL1_TX_DIR" 2>/dev/null || true
  PL1_TX_DIR=""
  PL1_TX_BACKED=()
  PL1_TX_CREATED=()
  return 0
}

pl1_tx_commit() {
  [ -n "$PL1_TX_DIR" ] || return 0
  rm -rf -- "$PL1_TX_DIR" 2>/dev/null || true
  PL1_TX_DIR=""
  PL1_TX_BACKED=()
  PL1_TX_CREATED=()
  return 0
}

pl1_die() {
  echo "${PL1_LOG_PREFIX:-pl1}: $*" >&2
  exit 1
}

pl1_resolve_sudo_user() {
  local script_name=${1:-${PL1_LOG_PREFIX:-script}} passwd_entry
  if [ "$(id -u)" -ne 0 ]; then
    pl1_die "must be run with sudo (root). Run: sudo ./$script_name"
  fi
  TARGET_USER=${SUDO_USER:-}
  if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ]; then
    pl1_die "cannot determine desktop user; run as your normal user with sudo, not from a root shell: sudo ./$script_name"
  fi
  if ! [[ "$TARGET_USER" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
    pl1_die "unsupported user name: $TARGET_USER"
  fi
  TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null) || pl1_die "unknown user: $TARGET_USER"
  TARGET_GID=$(id -g "$TARGET_USER" 2>/dev/null) || pl1_die "unknown user: $TARGET_USER"
  passwd_entry=$(getent passwd "$TARGET_USER" 2>/dev/null) || pl1_die "unknown user: $TARGET_USER"
  IFS=: read -r _ _ _ _ _ TARGET_HOME _ <<<"$passwd_entry"
  if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
    pl1_die "home directory not found for $TARGET_USER"
  fi
}

pl1_run_as_user() {
  runuser -u "$TARGET_USER" -- env \
    XDG_RUNTIME_DIR="/run/user/$TARGET_UID" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$TARGET_UID/bus" \
    "$@"
}
