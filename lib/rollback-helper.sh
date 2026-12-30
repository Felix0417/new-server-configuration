#!/usr/bin/env bash
# Standalone network-access rollback helper. It is copied outside the repository
# so that it still works if the SSH session or the checkout disappears.
set -uo pipefail
umask 077

STATE_DIR="/var/lib/server-setup"
TRANSACTION_DIR="$STATE_DIR/transaction"
LOCK_FILE="/run/server-setup-rollback.lock"
LOG_FILE="/var/log/server-setup/rollback.log"
BACKUP_PARENT="/var/backups/server-setup"
SYSCTL_MANAGED="/etc/sysctl.d/99-zz-server-setup.conf"
BOOT_GUARD_SERVICE="/etc/systemd/system/server-setup-rollback-boot.service"
BOOT_GUARD_TIMER="/etc/systemd/system/server-setup-rollback-boot.timer"

mkdir -p /var/log/server-setup
chmod 0700 /var/log/server-setup
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"

log() {
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >>"$LOG_FILE"
}

remove_boot_guard() {
  local timer_managed=0 service_managed=0
  if [[ -f $BOOT_GUARD_TIMER ]] && grep -Fq 'Managed by new-server-configuration' "$BOOT_GUARD_TIMER"; then
    timer_managed=1
  fi
  if [[ -f $BOOT_GUARD_SERVICE ]] && grep -Fq 'Managed by new-server-configuration' "$BOOT_GUARD_SERVICE"; then
    service_managed=1
  fi
  if ((timer_managed == 1)); then
    systemctl disable --now server-setup-rollback-boot.timer 9>&- >/dev/null 2>&1 || true
    rm -f -- "$BOOT_GUARD_TIMER"
  fi
  if ((service_managed == 1)); then
    rm -f -- "$BOOT_GUARD_SERVICE"
  fi
  if ((timer_managed == 1 || service_managed == 1)); then
    systemctl daemon-reload 9>&- >/dev/null 2>&1 || true
  fi
}

exec 9>"$LOCK_FILE"
if ! flock -w 30 9; then
  log "rollback: could not acquire lock"
  exit 1
fi

status="$(cat "$TRANSACTION_DIR/status" 2>/dev/null || true)"
case "$status" in
  armed | rolling_back | rollback_failed) ;;
  *)
    remove_boot_guard
    exit 0
    ;;
esac
# Once we hold the lock and begin restoring, a terminal hangup must not stop us.
trap '' HUP INT TERM

printf 'rolling_back\n' >"$TRANSACTION_DIR/status"

backup="$(cat "$TRANSACTION_DIR/backup" 2>/dev/null || true)"
backup_real="$(readlink -f -- "$backup" 2>/dev/null || true)"
if [[ -z $backup_real || "$backup_real" != "$BACKUP_PARENT"/* || ! -d "$backup_real" ]]; then
  log "rollback: invalid backup path: $backup"
  printf 'rollback_failed\n' >"$TRANSACTION_DIR/status"
  exit 1
fi

failed=0
fail() {
  log "rollback: $*"
  failed=1
}

reload_sshd() {
  if systemctl is-active --quiet ssh.service 2>/dev/null; then
    systemctl try-reload-or-restart ssh.service || fail "ssh.service reload failed"
  elif systemctl is-active --quiet sshd.service 2>/dev/null; then
    systemctl try-reload-or-restart sshd.service || fail "sshd.service reload failed"
  elif systemctl is-active --quiet ssh.socket 2>/dev/null; then
    log "rollback: ssh.socket is active; new connections read restored config"
  else
    fail "no active ssh service or socket"
  fi
}

log "rollback: restoring network access from $backup_real"

if [[ -f "$backup_real/etc/ssh/sshd_config" ]]; then
  cp -a -- "$backup_real/etc/ssh/sshd_config" /etc/ssh/sshd_config || fail "sshd_config restore failed"
else
  fail "sshd_config backup is missing"
fi

if [[ -d "$backup_real/etc/ssh/sshd_config.d" ]]; then
  rm -rf /etc/ssh/sshd_config.d
  cp -a -- "$backup_real/etc/ssh/sshd_config.d" /etc/ssh/sshd_config.d || fail "sshd_config.d restore failed"
else
  fail "sshd_config.d backup is missing"
fi

if [[ -d "$backup_real/etc/cloud/cloud.cfg.d" ]]; then
  mkdir -p /etc/cloud
  rm -rf /etc/cloud/cloud.cfg.d
  cp -a -- "$backup_real/etc/cloud/cloud.cfg.d" /etc/cloud/cloud.cfg.d || fail "cloud-init config restore failed"
fi

if [[ -f "$backup_real/etc/sysctl.d/99-zz-server-setup.conf" ]]; then
  mkdir -p /etc/sysctl.d
  cp -a -- "$backup_real/etc/sysctl.d/99-zz-server-setup.conf" "$SYSCTL_MANAGED" || fail "sysctl file restore failed"
elif [[ -f "$SYSCTL_MANAGED" ]] && head -n 1 "$SYSCTL_MANAGED" 2>/dev/null | grep -F 'Managed by new-server-configuration' >/dev/null; then
  rm -f -- "$SYSCTL_MANAGED"
fi
if [[ -f "$backup_real/sysctl-previous.tsv" ]]; then
  while IFS=$'\t' read -r key old_value; do
    if [[ ! $key =~ ^[A-Za-z0-9_.]+$ ]]; then
      fail "invalid sysctl key in backup"
      continue
    fi
    sysctl -q -w "$key=$old_value" || fail "sysctl restore failed: $key"
  done <"$backup_real/sysctl-previous.tsv"
fi

reload_sshd

if [[ -d "$backup_real/etc/ufw" ]]; then
  rm -rf /etc/ufw
  cp -a -- "$backup_real/etc/ufw" /etc/ufw || fail "ufw config restore failed"
else
  fail "ufw config backup is missing"
fi
if [[ -f "$backup_real/etc/default/ufw" ]]; then
  cp -a -- "$backup_real/etc/default/ufw" /etc/default/ufw || fail "ufw defaults restore failed"
fi
if command -v ufw >/dev/null 2>&1; then
  ufw --force disable >/dev/null 2>&1 || true
  ufw_status="$(LC_ALL=C ufw status 2>/dev/null || true)"
  if [[ "${ufw_status%%$'\n'*}" == "Status: active" ]]; then
    ufw --force reset >/dev/null 2>&1 || true
    ufw --force disable >/dev/null 2>&1 || true
    ufw_status="$(LC_ALL=C ufw status 2>/dev/null || true)"
    if [[ "${ufw_status%%$'\n'*}" == "Status: active" ]]; then
      fail "ufw still active after restore"
    fi
  fi
fi

if ((failed == 0)); then
  printf 'rolled_back\n' >"$TRANSACTION_DIR/status"
  remove_boot_guard
  log "rollback: network access restored"
  exit 0
fi

printf 'rollback_failed\n' >"$TRANSACTION_DIR/status"
log "rollback: completed with errors; recovery from provider console required"
exit 1
