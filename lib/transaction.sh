#!/usr/bin/env bash
# shellcheck shell=bash
# Backup, transactional watchdog and restore orchestration.

transaction_status() {
  if [[ -r "$TRANSACTION_DIR/status" ]]; then
    tr -d '\n' <"$TRANSACTION_DIR/status"
  fi
}

transaction_stop_timer() {
  systemctl stop "$ROLLBACK_UNIT.timer" "$ROLLBACK_UNIT.service" 9>&- 2>/dev/null || true
  systemctl reset-failed "$ROLLBACK_UNIT.timer" "$ROLLBACK_UNIT.service" 9>&- 2>/dev/null || true
}

transaction_timer_active() {
  systemctl is-active --quiet "${ROLLBACK_UNIT}.timer" 2>/dev/null
}

transaction_install_boot_guard() {
  ensure_managed_target "$BOOT_GUARD_SERVICE"
  ensure_managed_target "$BOOT_GUARD_TIMER"
  atomic_write "$BOOT_GUARD_SERVICE" 0644 <"$TEMPLATE_DIR/systemd-server-setup-rollback-boot.service"
  atomic_write "$BOOT_GUARD_TIMER" 0644 <"$TEMPLATE_DIR/systemd-server-setup-rollback-boot.timer"
  systemctl reset-failed server-setup-rollback-boot.timer server-setup-rollback-boot.service 9>&- 2>/dev/null || true
  systemctl daemon-reload 9>&- || die "Не удалось выполнить systemctl daemon-reload для boot-guard."
  systemctl enable server-setup-rollback-boot.timer 9>&- >/dev/null 2>&1 || die "Не удалось включить boot-guard таймер."
  systemctl is-enabled --quiet server-setup-rollback-boot.timer 9>&- || die "Boot-guard таймер не включился."
}

transaction_remove_boot_guard() {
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
    systemctl stop server-setup-rollback-boot.service 9>&- >/dev/null 2>&1 || true
    rm -f -- "$BOOT_GUARD_SERVICE"
  fi
  if ((timer_managed == 1 || service_managed == 1)); then
    systemctl daemon-reload 9>&- >/dev/null 2>&1 || true
  fi
}

transaction_prepare() {
  local status backup_dir
  status="$(transaction_status)"
  if [[ $status == "armed" || $status == "rolling_back" ]]; then
    die "Уже есть незавершённая сетевая транзакция ($status). Сначала завершите или откатите её."
  fi

  install -d -m 0700 "$BACKUP_ROOT" "$STATE_DIR"
  backup_dir="$(mktemp -d "$BACKUP_ROOT/network.XXXXXXXXXX")"
  install -d -m 0700 "$backup_dir/etc/ssh" "$backup_dir/etc/default"

  [[ -f /etc/ssh/sshd_config ]] || die "Не найден /etc/ssh/sshd_config."
  [[ -d /etc/ssh/sshd_config.d ]] || die "Не найден каталог /etc/ssh/sshd_config.d."
  cp -a -- /etc/ssh/sshd_config "$backup_dir/etc/ssh/sshd_config"
  cp -a -- /etc/ssh/sshd_config.d "$backup_dir/etc/ssh/sshd_config.d"

  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    install -d -m 0700 "$backup_dir/etc/cloud"
    cp -a -- /etc/cloud/cloud.cfg.d "$backup_dir/etc/cloud/cloud.cfg.d"
  fi

  [[ -d /etc/ufw ]] || die "Не найден каталог /etc/ufw: пакет ufw не установлен?"
  [[ -f /etc/default/ufw ]] || die "Не найден /etc/default/ufw: пакет ufw не установлен?"
  cp -a -- /etc/ufw "$backup_dir/etc/ufw"
  cp -a -- /etc/default/ufw "$backup_dir/etc/default/ufw"
  if [[ -f "$SYSCTL_FILE" ]]; then
    install -d -m 0700 "$backup_dir/etc/sysctl.d"
    cp -a -- "$SYSCTL_FILE" "$backup_dir/etc/sysctl.d/99-zz-server-setup.conf"
  fi

  install -m 0700 "$LIB_DIR/rollback-helper.sh" "$ROLLBACK_HELPER_INSTALLED"
  bash -n "$ROLLBACK_HELPER_INSTALLED" || die "Ошибка синтаксиса в rollback-helper.sh."

  TRANSACTION_BACKUP="$backup_dir"
  state_set backup_network "$backup_dir"
  state_set phase "verified"
  info "Резервная копия сетевых настроек: $backup_dir"
}

transaction_arm() {
  local status
  if [[ -z ${TRANSACTION_BACKUP:-} || ! -d $TRANSACTION_BACKUP ]]; then
    die "Резервная копия транзакции не подготовлена."
  fi
  status="$(transaction_status)"
  if [[ $status == "armed" || $status == "rolling_back" ]]; then
    die "Сетевая транзакция уже активна ($status)."
  fi

  transaction_stop_timer
  ensure_state_dir
  install -d -m 0700 "$TRANSACTION_DIR"
  printf '%s\n' "$TRANSACTION_BACKUP" >"$TRANSACTION_DIR/backup"
  chmod 0600 "$TRANSACTION_DIR/backup"
  printf 'armed\n' >"$TRANSACTION_DIR/status"
  chmod 0600 "$TRANSACTION_DIR/status"
  printf '%s\n' "$(date +%s)" >"$TRANSACTION_DIR/armed_at"
  chmod 0600 "$TRANSACTION_DIR/armed_at"

  systemctl stop server-setup-rollback-boot.timer server-setup-rollback-boot.service 9>&- >/dev/null 2>&1 || true
  transaction_install_boot_guard
  if ! systemd-run --quiet --collect --unit="$ROLLBACK_UNIT" --on-active=30min \
    --property=Restart=on-failure --property=RestartSec=30s \
    /bin/bash "$ROLLBACK_HELPER_INSTALLED" 9>&-; then
    printf 'failed\n' >"$TRANSACTION_DIR/status"
    transaction_remove_boot_guard
    die "Не удалось включить сторожевой таймер отката. Сетевые настройки не изменялись."
  fi
  if ! systemctl is-active --quiet "${ROLLBACK_UNIT}.timer" 9>&-; then
    transaction_stop_timer
    printf 'failed\n' >"$TRANSACTION_DIR/status"
    transaction_remove_boot_guard
    die "Сторожевой таймер не появился в systemd. Сетевые настройки не изменялись."
  fi
  info "Сторожевой таймер: если проверка входа B не будет подтверждена в течение 30 минут, доступ восстановится автоматически."
}

transaction_rearm() {
  local status
  ensure_state_dir
  exec 9>"$ROLLBACK_LOCK_FILE"
  if ! flock -w 30 9; then
    exec 9>&-
    die "Не удалось получить блокировку перед перевзведением таймера: возможно, откат уже выполняется."
  fi
  status="$(transaction_status)"
  if [[ $status != "armed" ]]; then
    exec 9>&-
    die "Нельзя заново взвести таймер: транзакция не активна (${status:-нет})."
  fi
  transaction_stop_timer
  systemctl stop server-setup-rollback-boot.timer server-setup-rollback-boot.service 9>&- >/dev/null 2>&1 || true
  transaction_install_boot_guard
  if ! systemd-run --quiet --collect --unit="$ROLLBACK_UNIT" --on-active=30min \
    --property=Restart=on-failure --property=RestartSec=30s \
    /bin/bash "$ROLLBACK_HELPER_INSTALLED" 9>&-; then
    exec 9>&-
    die "Не удалось заново включить сторожевой таймер. Текущая транзакция будет откатана."
  fi
  if ! systemctl is-active --quiet "${ROLLBACK_UNIT}.timer" 9>&-; then
    exec 9>&-
    die "Сторожевой таймер не появился после повторного взведения. Текущая транзакция будет откатана."
  fi
  exec 9>&-
  info "Таймер отката заново взведён на 30 минут для завершения проверки B."
}

transaction_confirm() {
  local status
  ensure_state_dir
  exec 9>"$ROLLBACK_LOCK_FILE"
  if ! flock -w 30 9; then
    exec 9>&-
    die "Не удалось получить блокировку транзакции: возможно, уже выполняется откат."
  fi

  status="$(transaction_status)"
  if [[ $status != "armed" ]]; then
    exec 9>&-
    die "Транзакция не активна (состояние: ${status:-нет}). Сторожевой таймер мог уже восстановить доступ."
  fi

  printf 'confirmed\n' >"$TRANSACTION_DIR/status"
  chmod 0600 "$TRANSACTION_DIR/status"
  if ! systemctl stop "${ROLLBACK_UNIT}.timer" 9>&- 2>/dev/null; then
    warn "Таймер отката не удалось остановить штатно; он не выполнит откат, потому что транзакция подтверждена."
  fi
  # The transient service unit is lazy-loaded and may not exist before the timer fires.
  systemctl stop "${ROLLBACK_UNIT}.service" 9>&- 2>/dev/null || true
  systemctl reset-failed "$ROLLBACK_UNIT.timer" "$ROLLBACK_UNIT.service" 9>&- 2>/dev/null || true
  transaction_remove_boot_guard
  exec 9>&-
  state_set phase "hardened"
  ok "Защита от блокировки снята: вход по ключу подтверждён после включения ограничений."
}

transaction_rollback_now() {
  local status
  status="$(transaction_status)"
  case "$status" in
    confirmed | rolled_back | failed | "")
      transaction_stop_timer
      transaction_remove_boot_guard
      return 0
      ;;
    armed | rolling_back | rollback_failed) ;;
    *)
      warn "Неизвестное состояние транзакции: $status."
      return 1
      ;;
  esac

  if [[ $status == "rollback_failed" ]]; then
    warn "Повторяю неудавшийся откат сетевых настроек..."
  elif [[ $status == "rolling_back" ]]; then
    warn "Ожидаю или повторяю незавершённый откат сетевых настроек..."
  else
    warn "Выполняется немедленный откат сетевых настроек..."
  fi

  if ! bash "$ROLLBACK_HELPER_INSTALLED"; then
    warn "Автоматический откат завершился с ошибкой. Используйте консоль провайдера и $LOG_DIR/rollback.log."
    return 1
  fi
  status="$(transaction_status)"
  if [[ $status == "rolled_back" ]]; then
    transaction_stop_timer
    ok "Сетевые настройки восстановлены из резервной копии."
    return 0
  fi
  warn "Состояние отката: ${status:-неизвестно}. Проверьте $LOG_DIR/rollback.log."
  return 1
}
