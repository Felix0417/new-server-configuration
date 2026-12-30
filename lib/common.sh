#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034
# Shared constants, logging, prompts, validation and small helpers.

if [[ -z ${PROJECT_ROOT:-} ]]; then
  PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fi
readonly PROJECT_ROOT
readonly LIB_DIR="$PROJECT_ROOT/lib"
readonly TEMPLATE_DIR="$PROJECT_ROOT/templates"

readonly STATE_DIR="/var/lib/server-setup"
readonly BACKUP_ROOT="/var/backups/server-setup"
readonly LOG_DIR="/var/log/server-setup"
readonly LOG_FILE="$LOG_DIR/install.log"
readonly LOCK_FILE="/run/server-setup.lock"
readonly ROLLBACK_LOCK_FILE="/run/server-setup-rollback.lock"
readonly TRANSACTION_DIR="$STATE_DIR/transaction"
readonly ROLLBACK_UNIT="server-setup-rollback"
readonly ROLLBACK_HELPER_INSTALLED="$STATE_DIR/rollback-helper.sh"
readonly BOOT_GUARD_SERVICE="/etc/systemd/system/server-setup-rollback-boot.service"
readonly BOOT_GUARD_TIMER="/etc/systemd/system/server-setup-rollback-boot.timer"

readonly CHALLENGE_PREFIX="/run/server-setup-gate"
readonly SSH_HARDENING_FILE="/etc/ssh/sshd_config.d/00-server-setup.conf"
readonly CLOUD_INIT_FILE="/etc/cloud/cloud.cfg.d/99-server-setup-ssh.cfg"
readonly SYSCTL_FILE="/etc/sysctl.d/99-zz-server-setup.conf"
readonly FAIL2BAN_FILE="/etc/fail2ban/jail.d/zz-server-setup-sshd.local"
readonly APT_PERIODIC_FILE="/etc/apt/apt.conf.d/99-server-setup-periodic"
readonly APT_UNATTENDED_FILE="/etc/apt/apt.conf.d/99-server-setup-unattended"

DRY_RUN=0
RESUME=0
LOG_READY=0
INSTALL_LOCK_HELD=0
ACTIVE_GATE_DIR=""
STATE_PHASE=""
STATE_ADMIN=""
STATE_SSH_PORT=""
STATE_SSH_PORTS=""
SSH_PORT=""
SSH_PORTS=""
TRANSACTION_BACKUP=""
IS_CONTAINER=0
CONTAINER_TYPE=""
OS_ID=""
OS_VERSION=""

if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_BOLD=$'\033[1m'
  C_RESET=$'\033[0m'
else
  C_RED=''
  C_GREEN=''
  C_YELLOW=''
  C_BLUE=''
  C_BOLD=''
  C_RESET=''
fi

_emit() {
  local color="${1:-}" level="${2:-INFO}" message="${3:-}"
  local stamp
  stamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  printf '%s[%s] %-5s%s %s\n' "$color" "$stamp" "$level" "$C_RESET" "$message" >&2
  if ((LOG_READY == 1)) && [[ -n ${LOG_FILE:-} ]]; then
    printf '[%s] %-5s %s\n' "$stamp" "$level" "$message" >>"$LOG_FILE"
  fi
}

info() { _emit "$C_BLUE" "INFO" "$*"; }
ok() { _emit "$C_GREEN" "OK" "$*"; }
warn() { _emit "$C_YELLOW" "WARN" "$*"; }
die() {
  _emit "$C_RED" "ERROR" "$*"
  exit 1
}

section() {
  local message="${1:-}"
  printf '\n%s== %s ==%s\n' "$C_BOLD" "$message" "$C_RESET" >&2
  if ((LOG_READY == 1)) && [[ -n ${LOG_FILE:-} ]]; then
    printf '\n== %s ==\n' "$message" >>"$LOG_FILE"
  fi
}

setup_logging() {
  if ((DRY_RUN == 1)); then
    LOG_READY=0
    return 0
  fi
  install -d -m 0700 "$LOG_DIR"
  if [[ ! -e $LOG_FILE ]]; then
    install -m 0600 /dev/null "$LOG_FILE"
  fi
  chmod 0600 "$LOG_FILE"
  LOG_READY=1
  printf '\n========== server-setup %s ==========\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >>"$LOG_FILE"
}

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Запустите скрипт через sudo: sudo ./setup.sh"
  fi
}

require_tty() {
  if [[ ! -t 0 || ! -t 1 ]]; then
    die "Нужен интерактивный терминал (TTY). Не запускайте через пайп или cron."
  fi
}

setup_lock() {
  if ((DRY_RUN == 1)); then
    return 0
  fi
  exec 8>"$LOCK_FILE"
  if ! flock -n 8; then
    die "Другой экземпляр setup.sh уже запущен."
  fi
  INSTALL_LOCK_HELD=1
}

confirm() {
  local question="${1:-}" default="${2:-n}" answer lower
  local suffix="[y/N] "
  if [[ $default == "y" ]]; then
    suffix="[Y/n] "
  fi
  while true; do
    if ! read -r -p "$question $suffix" answer; then
      die "Ввод прерван."
    fi
    answer="${answer:-$default}"
    lower="${answer,,}"
    case "$lower" in
      y | yes | д | да) return 0 ;;
      n | no | н | нет) return 1 ;;
      *) warn "Ответьте y или n." ;;
    esac
  done
}

prompt_line() {
  local __var="$1" prompt="$2" default="${3:-}" answer
  if [[ -n $default ]]; then
    read -r -p "$prompt [$default]: " answer || die "Ввод прерван."
    answer="${answer:-$default}"
  else
    read -r -p "$prompt: " answer || die "Ввод прерван."
  fi
  printf -v "$__var" '%s' "$answer"
}

trim() {
  local value="${1:-}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

valid_username() {
  local user="${1:-}"
  [[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || return 1
  [[ $user != "root" ]] || return 1
}

# Sets VALID_KEY_LINE, VALID_KEY_BLOB, VALID_KEY_FINGERPRINT, VALID_KEY_BITS.
# Returns 0 for a valid public key, 2 for something resembling a private key,
# and 1 for every other invalid input. Never prints the key material.
validate_public_key() {
  local input="${1:-}" type blob tmp out bits fingerprint
  local re='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp[0-9]+@openssh.com)[[:space:]]+([A-Za-z0-9+/=]+)([[:space:]].*)?$'

  VALID_KEY_LINE=""
  VALID_KEY_BLOB=""
  VALID_KEY_FINGERPRINT=""
  VALID_KEY_BITS=""

  if [[ -z $input || $input == *$'\r'* || $input == *$'\n'* ]]; then
    return 1
  fi
  if [[ $input == *"PRIVATE KEY"* ]]; then
    return 2
  fi
  if [[ ! $input =~ $re ]]; then
    return 1
  fi

  type="${BASH_REMATCH[1]}"
  blob="${BASH_REMATCH[2]}"
  tmp="$(mktemp)" || return 1
  chmod 0600 "$tmp" || {
    rm -f -- "$tmp"
    return 1
  }
  printf '%s %s\n' "$type" "$blob" >"$tmp"
  if ! out="$(ssh-keygen -l -f "$tmp" 2>/dev/null)"; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"

  bits="$(awk '{print $1; exit}' <<<"$out")"
  fingerprint="$(awk '{print $2; exit}' <<<"$out")"
  if [[ ! $bits =~ ^[0-9]+$ || -z $fingerprint ]]; then
    return 1
  fi
  if [[ $type == "ssh-rsa" && $bits -lt 3072 ]]; then
    return 1
  fi
  if [[ $type != "ssh-rsa" && $bits -lt 1 ]]; then
    return 1
  fi

  VALID_KEY_LINE="$type $blob"
  VALID_KEY_BLOB="$blob"
  VALID_KEY_FINGERPRINT="$fingerprint"
  VALID_KEY_BITS="$bits"
  return 0
}

random_token() {
  od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
}

detect_os() {
  if [[ ! -r /etc/os-release ]]; then
    die "Не удалось определить ОС: /etc/os-release недоступен."
  fi
  OS_ID="$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2; exit}' /etc/os-release)"
  OS_VERSION="$(awk -F= '$1 == "VERSION_ID" {gsub(/"/, "", $2); print $2; exit}' /etc/os-release)"
}

check_supported_os() {
  case "$OS_ID:$OS_VERSION" in
    debian:13 | debian:13.*) return 0 ;;
    ubuntu:24.04 | ubuntu:24.04.* | ubuntu:26.04 | ubuntu:26.04.*) return 0 ;;
    *) return 1 ;;
  esac
}

detect_container() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    CONTAINER_TYPE="$(systemd-detect-virt --container 2>/dev/null || true)"
    if [[ -n $CONTAINER_TYPE && $CONTAINER_TYPE != "none" ]]; then
      IS_CONTAINER=1
    fi
  fi
}

ensure_state_dir() {
  install -d -m 0700 "$STATE_DIR"
}

state_set() {
  local key="${1:-}" value="${2:-}" tmp
  if ((DRY_RUN == 1)); then
    return 0
  fi
  [[ $key =~ ^[a-z][a-z0-9_]*$ ]] || die "Недопустимый ключ состояния: $key"
  ensure_state_dir
  tmp="$(mktemp "$STATE_DIR/.${key}.XXXXXX")"
  printf '%s\n' "$value" >"$tmp"
  chmod 0600 "$tmp"
  mv -f -- "$tmp" "$STATE_DIR/$key"
}

state_get() {
  local key="${1:-}"
  if [[ -r "$STATE_DIR/$key" ]]; then
    tr -d '\n' <"$STATE_DIR/$key"
  fi
}

load_state() {
  STATE_PHASE="$(state_get phase)"
  STATE_ADMIN="$(state_get admin)"
  STATE_SSH_PORT="$(state_get ssh_port)"
  STATE_SSH_PORTS="$(state_get ssh_ports)"
}

ensure_managed_target() {
  local target="${1:-}"
  [[ -n $target ]] || return 1
  if [[ -L $target ]]; then
    die "Управляемый путь $target является симлинком; отказ."
  fi
  if [[ -e $target ]] && ! grep -Fq 'Managed by new-server-configuration' "$target"; then
    die "Файл $target уже существует и не принадлежит этому установщику. Он не будет перезаписан."
  fi
}

atomic_write() {
  local target="${1:-}" mode="${2:-}" directory tmp
  [[ -n $target ]] || return 1
  directory="$(dirname -- "$target")"
  tmp="$(mktemp "$directory/.server-setup.XXXXXX")" || return 1
  if ! cat >"$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod "$mode" "$tmp" || {
    rm -f -- "$tmp"
    return 1
  }
  mv -f -- "$tmp" "$target"
}

run_logged() {
  if ((DRY_RUN == 1)); then
    return 0
  fi
  "$@" 2>&1 | tee -a "$LOG_FILE"
}

get_sshd_binary() {
  if [[ -x /usr/sbin/sshd ]]; then
    printf '/usr/sbin/sshd'
  elif command -v sshd >/dev/null 2>&1; then
    command -v sshd
  else
    return 1
  fi
}

sshd_effective() {
  local _user="${1:-}" binary
  local -a args=(-T)
  binary="$(get_sshd_binary)" || return 1
  if [[ -n $_user ]]; then
    args+=(-C "user=$_user,host=localhost,addr=127.0.0.1")
  fi
  LC_ALL=C "$binary" "${args[@]}" 2>/dev/null
}

require_command() {
  local command_name="$1"
  command -v "$command_name" >/dev/null 2>&1 || die "Не найдена обязательная команда: $command_name"
}
