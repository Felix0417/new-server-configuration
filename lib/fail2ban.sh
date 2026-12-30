#!/usr/bin/env bash
# shellcheck shell=bash
# Fail2ban sshd jail with UFW as the blocking backend.

fail2ban_failsafe_cleanup() {
  local test_ip="$1"
  fail2ban-client set sshd unbanip "$test_ip" >/dev/null 2>&1 || true
}

configure_fail2ban() {
  local test_ip="192.0.2.123" rendered ufw_output admin_ip suffix=""
  section "Fail2ban"

  require_command fail2ban-client
  require_command ufw
  ufw_is_active || die "UFW не активен: fail2ban с banaction=ufw не сможет блокировать адреса."

  ensure_managed_target "$FAIL2BAN_FILE"
  install -d -m 0755 /etc/fail2ban/jail.d
  admin_ip="$(state_get admin_ip)"
  if [[ $admin_ip =~ ^[0-9A-Fa-f:.]+$ ]]; then
    suffix=" $admin_ip"
  else
    warn "Не удалось определить IP оператора для ignoreip; whitelist ограничен loopback."
  fi
  rendered="$(sed -e "s/__PORT__/${SSH_PORTS// /,}/g" -e "s|__ADMIN_IP__|$suffix|g" "$TEMPLATE_DIR/fail2ban-sshd.local")"
  if [[ $rendered == *__PORT__* || $rendered == *__ADMIN_IP__* ]]; then
    die "Не удалось подставить параметры в конфигурацию fail2ban."
  fi
  printf '%s\n' "$rendered" | atomic_write "$FAIL2BAN_FILE" 0644

  if ! fail2ban-client -t; then
    die "Конфигурация fail2ban не прошла проверку fail2ban-client -t."
  fi

  systemctl enable --now fail2ban.service >/dev/null 2>&1 || die "Не удалось включить fail2ban.service."
  systemctl restart fail2ban.service || die "Не удалось перезапустить fail2ban.service."
  sleep 1
  systemctl is-active --quiet fail2ban.service || die "fail2ban.service не активен."

  if ! fail2ban-client status sshd >/dev/null 2>&1; then
    die "Jail sshd не загрузился."
  fi

  fail2ban_failsafe_cleanup "$test_ip"
  if ! fail2ban-client set sshd banip "$test_ip" >/dev/null; then
    die "Не удалось проверить бан через fail2ban (команда banip)."
  fi
  ufw_output="$(LC_ALL=C ufw status 2>/dev/null || true)"
  if ! grep -Fq "$test_ip" <<<"$ufw_output"; then
    fail2ban_failsafe_cleanup "$test_ip"
    die "Тестовый бан не появился в UFW; banaction=ufw не работает."
  fi
  if ! fail2ban-client set sshd unbanip "$test_ip" >/dev/null; then
    fail2ban_failsafe_cleanup "$test_ip"
    die "Тестовый адрес не удалось разбанить; проверьте UFW вручную."
  fi
  ufw_output="$(LC_ALL=C ufw status 2>/dev/null || true)"
  if grep -Fq "$test_ip" <<<"$ufw_output"; then
    fail2ban_failsafe_cleanup "$test_ip"
    die "Тестовый бан остался в UFW после unban."
  fi

  ok "Fail2ban активен; jail sshd использует UFW, тестовый бан/разбан подтверждены."
}
