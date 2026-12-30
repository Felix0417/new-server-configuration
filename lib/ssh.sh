#!/usr/bin/env bash
# shellcheck shell=bash
# Managed sshd policy and reload/validation helpers.

render_ssh_hardening() {
  local admin="${1:-}"
  [[ -n $admin ]] || return 1
  sed "s/__ADMIN__/$admin/g" "$TEMPLATE_DIR/sshd-00-server-setup.conf"
}

key_include_present() {
  grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf([[:space:]]|$)' /etc/ssh/sshd_config
}

ssh_include_adds_port_or_key_settings() {
  local risky
  if key_include_present; then
    return 1
  fi
  risky="$(grep -RhsE '^[[:space:]]*(Port|ListenAddress|AddressFamily|AuthorizedKeysFile)[[:space:]]' \
    /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true)"
  [[ -n $risky ]]
}

ensure_sshd_include() {
  local mode
  if key_include_present; then
    return 0
  fi
  if [[ -L /etc/ssh/sshd_config ]]; then
    die "/etc/ssh/sshd_config является симлинком; автоматическое добавление Include небезопасно."
  fi
  mode="$(stat -c %a /etc/ssh/sshd_config)"
  {
    printf '# Managed by new-server-configuration: load managed drop-ins first.\n'
    printf 'Include /etc/ssh/sshd_config.d/*.conf\n\n'
    cat /etc/ssh/sshd_config
  } | atomic_write /etc/ssh/sshd_config "$mode"
  if ! LC_ALL=C sshd -t; then
    die "Добавление Include в /etc/ssh/sshd_config сделало конфигурацию невалидной."
  fi
  info "В /etc/ssh/sshd_config добавлен Include для managed drop-in."
}

write_ssh_hardening() {
  local admin="${1:-}"
  ensure_managed_target "$SSH_HARDENING_FILE"
  install -d -m 0755 /etc/ssh/sshd_config.d
  render_ssh_hardening "$admin" | atomic_write "$SSH_HARDENING_FILE" 0644
}

write_cloud_init_ssh_policy() {
  if [[ ! -d /etc/cloud ]]; then
    info "cloud-init не установлен; отдельная cloud-настройка SSH не требуется."
    return 0
  fi
  ensure_managed_target "$CLOUD_INIT_FILE"
  install -d -m 0755 /etc/cloud/cloud.cfg.d
  atomic_write "$CLOUD_INIT_FILE" 0644 <"$TEMPLATE_DIR/cloud-init-99-server-setup-ssh.cfg"
}

reload_ssh_service() {
  local unit
  unit="$(active_ssh_unit)"
  if [[ -z $unit ]]; then
    die "SSH-сервис не активен перед перезагрузкой конфигурации."
  fi
  if [[ $unit == "ssh.socket" ]]; then
    info "Активен ssh.socket: новые соединения запустят sshd с новой конфигурацией. Текущий сеанс не перезапускается."
    return 0
  fi
  if ! systemctl try-reload-or-restart "$unit"; then
    die "Не удалось перезагрузить $unit с новой конфигурацией."
  fi
  sleep 1
  [[ -n $(active_ssh_unit) ]] || die "После перезагрузки конфигурации SSH-сервис не активен."
}

ssh_config_is_hardened() {
  local admin="${STATE_ADMIN:-}" effective admin_effective allowed keys_file
  [[ -n $admin ]] || return 1
  command -v sshd >/dev/null 2>&1 || return 1
  effective="$(sshd_effective 2>/dev/null || true)"
  admin_effective="$(sshd_effective "$admin" 2>/dev/null || true)"
  [[ -n $effective && -n $admin_effective ]] || return 1

  if ! grep -Eiq '^passwordauthentication no$' <<<"$effective" \
    || ! grep -Eiq '^kbdinteractiveauthentication no$' <<<"$effective" \
    || ! grep -Eiq '^pubkeyauthentication yes$' <<<"$effective" \
    || ! grep -Eiq '^authenticationmethods publickey$' <<<"$effective" \
    || ! grep -Eiq '^permitrootlogin no$' <<<"$effective" \
    || ! grep -Eiq '^permitemptypasswords no$' <<<"$effective" \
    || ! grep -Eiq '^maxauthtries 3$' <<<"$effective" \
    || ! grep -Eiq '^maxsessions 3$' <<<"$effective" \
    || ! grep -Eiq '^logingracetime 900$' <<<"$effective" \
    || ! grep -Eiq '^permituserenvironment no$' <<<"$effective" \
    || ! grep -Eiq '^usedns no$' <<<"$effective"; then
    return 1
  fi
  if ! grep -Eiq '^authenticationmethods publickey$' <<<"$admin_effective" \
    || ! grep -Eiq '^passwordauthentication no$' <<<"$admin_effective" \
    || ! grep -Eiq '^kbdinteractiveauthentication no$' <<<"$admin_effective"; then
    return 1
  fi
  if grep -Eiq '^allowgroups[[:space:]]+.+' <<<"$effective"; then
    return 1
  fi
  keys_file="$(awk '$1 == "authorizedkeysfile" {print}' <<<"$effective")"
  [[ $keys_file == *".ssh/authorized_keys"* ]] || return 1
  allowed="$(awk '$1 == "allowusers" {for (i = 2; i <= NF; i++) print $i}' <<<"$effective" | sort -u | tr '\n' ' ')"
  [[ "${allowed% }" == "$admin" ]] || return 1
  return 0
}

assert_ssh_hardened() {
  local syntax
  section "Проверка эффективной конфигурации sshd"
  if ! syntax="$(LC_ALL=C sshd -t 2>&1)"; then
    die "sshd -t не прошёл: $syntax"
  fi
  if ! ssh_config_is_hardened; then
    die "Эффективная конфигурация sshd не соответствует требуемой политике (пароль/root/publickey/AllowUsers). Установщик вернёт прежние настройки."
  fi
  [[ -n "$(active_ssh_unit)" ]] || die "SSH-сервис не активен после применения конфигурации."
  ok "sshd -t пройден; эффективные passwordauthentication=no, permitrootlogin=no, authenticationmethods=publickey подтверждены."
}

apply_ssh_hardening() {
  section "Настройка SSH"
  ensure_sshd_include
  write_ssh_hardening "$STATE_ADMIN"
  write_cloud_init_ssh_policy

  if ! LC_ALL=C sshd -t; then
    die "Новая конфигурация sshd не прошла проверку sshd -t."
  fi
  if ! ssh_config_is_hardened; then
    die "Эффективная конфигурация sshd не совпала с нужной политикой до перезагрузки сервиса."
  fi
  reload_ssh_service
  configure_ssh_ports
  assert_ssh_hardened
}
