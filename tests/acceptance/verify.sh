#!/usr/bin/env bash
# shellcheck disable=SC1091
# Read-only acceptance check. Run as root on a configured disposable server.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/system.sh"
source "$REPO_ROOT/lib/admin.sh"
source "$REPO_ROOT/lib/ssh.sh"
source "$REPO_ROOT/lib/network.sh"

require_root
load_state
detect_os
detect_container

PASSED=0
FAILED=0

pass() {
  PASSED=$((PASSED + 1))
  printf 'ok   - %s\n' "$1"
}

fail() {
  FAILED=$((FAILED + 1))
  printf 'FAIL - %s\n' "$1" >&2
}

check() {
  local description="$1"
  shift
  if "$@"; then
    pass "$description"
  else
    fail "$description"
  fi
}

if [[ ${STATE_PHASE:-} == "complete" ]]; then
  pass "установка отмечена завершённой"
else
  fail "установка не отмечена завершённой"
fi
if [[ -z ${STATE_ADMIN:-} ]]; then
  fail "в состоянии нет администратора"
  printf '\nИтог: %d пройдено, %d провалено\n' "$PASSED" "$FAILED"
  exit 1
fi

STATE_ADMIN="$(state_get admin)"
SSH_PORTS="${STATE_SSH_PORTS:-${STATE_SSH_PORT:-$(read_ssh_ports || true)}}"
SSH_PORT="${SSH_PORTS%% *}"

check "эффективная конфигурация sshd соответствует политике" ssh_config_is_hardened
check "SSH-сервис или socket активен" test -n "$(active_ssh_unit)"
if systemctl is-enabled --quiet ssh.socket 2>/dev/null \
  || systemctl is-enabled --quiet ssh.service 2>/dev/null \
  || systemctl is-enabled --quiet sshd.service 2>/dev/null; then
  pass "SSH включён в автозагрузку"
else
  fail "SSH включён в автозагрузку"
fi
check "UFW активен" ufw_is_active

ufw_verbose="$(LC_ALL=C ufw status verbose 2>/dev/null || true)"
if grep -Fq 'Status: active' <<<"$ufw_verbose"; then pass "ufw status: active"; else fail "ufw status: active"; fi
if grep -Eq '^Default: deny \(incoming\), allow \(outgoing\)' <<<"$ufw_verbose"; then
  pass "UFW политика deny incoming / allow outgoing"
else
  fail "UFW политика deny incoming / allow outgoing"
fi
for port in $SSH_PORTS; do
  if grep -Fq "${port}/tcp" <<<"$ufw_verbose"; then
    pass "UFW разрешает SSH-порт ${port}/tcp"
  else
    fail "UFW разрешает SSH-порт ${port}/tcp"
  fi
done

if systemctl is-active --quiet fail2ban.service 2>/dev/null; then pass "fail2ban.service активен"; else fail "fail2ban.service активен"; fi
if fail2ban-client status sshd >/dev/null 2>&1; then pass "jail sshd загружен"; else fail "jail sshd загружен"; fi
if [[ ! -e /etc/systemd/system/server-setup-rollback-boot.timer && ! -e /etc/systemd/system/server-setup-rollback-boot.service ]]; then
  pass "boot-guard удалён после завершения"
else
  fail "boot-guard удалён после завершения"
fi

apt_dump="$(apt-config dump 2>/dev/null || true)"
if grep -Fq 'APT::Periodic::Unattended-Upgrade "1";' <<<"$apt_dump"; then pass "автообновления включены"; else fail "автообновления включены"; fi
if grep -Fq 'Unattended-Upgrade::Automatic-Reboot "false";' <<<"$apt_dump"; then pass "автоперезагрузка запрещена"; else fail "автоперезагрузка запрещена"; fi

admin_home_dir="$(admin_home "$STATE_ADMIN")"
if [[ -n $admin_home_dir ]]; then
  ssh_mode="$(stat -c %a "$admin_home_dir/.ssh" 2>/dev/null || true)"
  key_mode="$(stat -c %a "$admin_home_dir/.ssh/authorized_keys" 2>/dev/null || true)"
  if [[ $ssh_mode == "700" ]]; then
    pass "права ~/.ssh = 700"
  else
    fail "права ~/.ssh = 700 (сейчас: ${ssh_mode:-нет})"
  fi
  if [[ $key_mode == "600" ]]; then
    pass "права authorized_keys = 600"
  else
    fail "права authorized_keys = 600 (сейчас: ${key_mode:-нет})"
  fi
else
  fail "домашний каталог администратора найден"
fi

if [[ -d /etc/cloud ]]; then
  if [[ -f "$CLOUD_INIT_FILE" ]] && grep -Fq 'ssh_pwauth: false' "$CLOUD_INIT_FILE"; then
    pass "cloud-init не вернёт парольный SSH"
  else
    fail "cloud-init не вернёт парольный SSH"
  fi
fi

if ((IS_CONTAINER == 0)); then
  if [[ -f "$SYSCTL_FILE" ]] && head -n 1 "$SYSCTL_FILE" | grep -Fq 'Managed by new-server-configuration'; then
    pass "sysctl drop-in установлен и помечен как управляемый"
  else
    fail "sysctl drop-in установлен и помечен как управляемый"
  fi
  if [[ "$(sysctl -n net.ipv4.tcp_syncookies 2>/dev/null || true)" == "1" ]]; then pass "tcp_syncookies=1"; else fail "tcp_syncookies=1"; fi
  if [[ "$(sysctl -n kernel.randomize_va_space 2>/dev/null || true)" == "2" ]]; then pass "randomize_va_space=2"; else fail "randomize_va_space=2"; fi
  if [[ "$(sysctl -n net.ipv4.conf.all.accept_redirects 2>/dev/null || true)" == "0" ]]; then pass "accept_redirects=0"; else fail "accept_redirects=0"; fi
else
  warn "Контейнер: проверка sysctl пропущена."
fi

sudo_output="$(LC_ALL=C sudo -l -U "$STATE_ADMIN" 2>&1 || true)"
if grep -Fq 'NOPASSWD' <<<"$sudo_output"; then fail "sudo для администратора не содержит NOPASSWD"; else pass "sudo для администратора без NOPASSWD"; fi

cat <<'EOF'

Эту проверку нельзя считать полной заменой ручным тестам. Вручную проверьте:
  - новый вход по ключу под администратором;
  - отказ парольного входа и root-входа;
  - отказ существующей неразрешённой учётной записи с ключом;
  - вход после перезагрузки;
  - отсутствие изменений cloud-init.

Примеры негативных проверок:
  ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password -o KbdInteractiveAuthentication=no admin@SERVER
  ssh -o PreferredAuthentications=publickey root@SERVER

Подробный сценарий: docs/TESTING.md.
EOF

printf '\nИтог: %d пройдено, %d провалено\n' "$PASSED" "$FAILED"
((FAILED == 0))
