#!/usr/bin/env bash
# shellcheck shell=bash
# Interactive first-boot hardening for Debian 13 / Ubuntu 24.04 / Ubuntu 26.04.

set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/transaction.sh
source "$SCRIPT_DIR/lib/transaction.sh"
# shellcheck source=lib/preflight.sh
source "$SCRIPT_DIR/lib/preflight.sh"
# shellcheck source=lib/system.sh
source "$SCRIPT_DIR/lib/system.sh"
# shellcheck source=lib/admin.sh
source "$SCRIPT_DIR/lib/admin.sh"
# shellcheck source=lib/verify.sh
source "$SCRIPT_DIR/lib/verify.sh"
# shellcheck source=lib/ssh.sh
source "$SCRIPT_DIR/lib/ssh.sh"
# shellcheck source=lib/network.sh
source "$SCRIPT_DIR/lib/network.sh"
# shellcheck source=lib/fail2ban.sh
source "$SCRIPT_DIR/lib/fail2ban.sh"
# shellcheck source=lib/report.sh
source "$SCRIPT_DIR/lib/report.sh"

HELP_REQUESTED=0
HUP_EXIT=0
POSTCHECK_FAILED=0
POSTCHECK_RAN=0

usage() {
  cat <<'EOF'
Использование: sudo ./setup.sh [OPTIONS]

Интерактивно настраивает новый сервер Debian 13 / Ubuntu 24.04 / Ubuntu 26.04:
обновляет систему, создаёт администратора, требует доказанный вход по SSH-ключу,
закрывает парольный и root-SSH, настраивает UFW, fail2ban, sysctl и
автоматические обновления безопасности.

Параметры:
  --dry-run   Показать план и провести читаемые проверки, ничего не менять.
  --resume    Продолжить прерванный запуск (повторные проверки входа обязательны).
  --help      Показать эту справку.

Пароль и приватный ключ не сохраняются. Скрипт не меняет порт SSH, не перезагружает
сервер и не отключает консоль провайдера. Без второго SSH-сеанса и публичного ключа
он не отключает парольный вход. После завершения скрипт сам запускает
tests/acceptance/verify.sh.
EOF
}

parse_args() {
  while (($# > 0)); do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --resume) RESUME=1 ;;
      --help | -h) HELP_REQUESTED=1 ;;
      *) die "Неизвестный параметр: $1. Используйте --help." ;;
    esac
    shift
  done
}

on_exit() {
  local rc=$? tx
  trap - EXIT INT TERM HUP
  exec 9>&- 2>/dev/null || true
  cleanup_gate_dir || true
  if ((DRY_RUN == 0)); then
    tx="$(transaction_status || true)"
    if ((HUP_EXIT == 1)); then
      warn "SSH-сеанс прерван (SIGHUP). Настройки не откатываются немедленно."
      if ((INSTALL_LOCK_HELD == 1)) && [[ $tx == "armed" || $tx == "rolling_back" ]]; then
        if transaction_timer_active; then
          warn "Сторожевой таймер продолжит работу. Подключитесь заново и выполните sudo ./setup.sh --resume, чтобы завершить проверку входа B."
        else
          warn "Активного сторожа не найдено; запускаю немедленное восстановление доступа."
          transaction_rollback_now || true
        fi
      fi
      exit 129
    fi
    if ((INSTALL_LOCK_HELD == 1)) && [[ $tx == "armed" || $tx == "rolling_back" ]]; then
      warn "Запуск завершается с кодом $rc при активной сетевой транзакции. Запускаю безопасный откат."
      transaction_rollback_now || true
    fi
    if ((rc != 0)); then
      if ((POSTCHECK_FAILED == 1)); then
        printf 'Настройка применена, но автоматическая проверка нашла замечания (код %s). Исправьте их и повторите: sudo tests/acceptance/verify.sh.\n' "$rc" >&2
      else
        print_failure_recovery_hint || true
        printf 'Установка не завершена (код %s). Исправьте причину и повторите: sudo ./setup.sh --resume\n' "$rc" >&2
      fi
    fi
  fi
  exit "$rc"
}

choose_runtime_ports() {
  local ports="${STATE_SSH_PORTS:-}" port
  if [[ -z $ports && ${STATE_SSH_PORT:-} =~ ^[0-9]+$ ]]; then
    ports="$STATE_SSH_PORT"
  fi
  if [[ -z $ports ]]; then
    ports="$(read_ssh_ports || true)"
  fi
  [[ -n $ports ]] || die "Не удалось определить порты SSH. Сервис SSH активен?"
  for port in $ports; do
    [[ $port =~ ^[0-9]+$ ]] || die "Некорректный порт SSH в состоянии: $port."
  done
  SSH_PORTS="$ports"
  SSH_PORT="${ports%% *}"
}

run_post_install_verification() {
  local verifier="$PROJECT_ROOT/tests/acceptance/verify.sh"
  POSTCHECK_RAN=1
  section "Автоматическая проверка после установки"
  if [[ ! -f $verifier ]]; then
    POSTCHECK_FAILED=1
    warn "Не найден $verifier."
    return 1
  fi
  sleep 2
  if bash "$verifier"; then
    POSTCHECK_FAILED=0
    ok "Автоматическая проверка после установки пройдена."
    return 0
  fi
  POSTCHECK_FAILED=1
  warn "Автоматическая проверка после установки нашла замечания. Исправьте их и повторите: sudo tests/acceptance/verify.sh."
  return 1
}

post_commit_stages() {
  local tx
  tx="$(transaction_status || true)"
  if [[ $tx != "confirmed" && ${STATE_PHASE:-} != "hardened" ]]; then
    die "Сетевые настройки ещё не подтверждены; нельзя переходить к fail2ban."
  fi
  if [[ -z ${STATE_ADMIN:-} ]]; then
    die "В состоянии нет администратора; запуск нельзя безопасно продолжить."
  fi

  assert_security_packages_installed
  choose_runtime_ports
  assert_ssh_hardened
  ufw_is_active || die "UFW не активен, хотя сетевой этап считается завершённым."
  configure_fail2ban
  configure_unattended_upgrades
  state_set phase complete
  run_post_install_verification || true
  print_summary
  if ((POSTCHECK_FAILED == 1)); then
    return 1
  fi
}

resolve_and_maybe_finish_network() {
  local tx
  tx="$(transaction_status || true)"
  case "$tx" in
    rolling_back | rollback_failed)
      warn "Обнаружен незавершённый откат сетевых настроек; пробую завершить его перед продолжением."
      transaction_rollback_now || die "Повторный откат завершился с ошибкой. Используйте консоль провайдера и $LOG_DIR/rollback.log."
      return 0
      ;;
    armed)
      choose_runtime_ports
      if [[ -n ${STATE_ADMIN:-} ]] && ssh_config_is_hardened && ufw_is_active; then
        info "Найдена активная сетевая транзакция с применёнными настройками. Требуется только проверка входа B."
        assert_security_packages_installed
        transaction_rearm
        verify_new_key_login "B" "$STATE_ADMIN" 1
        transaction_confirm
        post_commit_stages
        exit 0
      fi
      warn "Незавершённая сетевая транзакция не содержит полного набора ограничений. Откатываю её перед повторным запуском."
      transaction_rollback_now || die "Не удалось откатить незавершённую транзакцию."
      ;;
    confirmed)
      state_set phase "hardened"
      STATE_PHASE="hardened"
      post_commit_stages
      exit 0
      ;;
    rolled_back | failed | "") ;;
    *)
      die "Неизвестное состояние сетевой транзакции: $tx."
      ;;
  esac
}

main() {
  parse_args "$@"
  if ((HELP_REQUESTED == 1)); then
    usage
    exit 0
  fi

  require_root
  require_tty
  setup_logging
  trap 'on_exit' EXIT
  trap 'exit 130' INT TERM
  trap 'HUP_EXIT=1; exit 129' HUP
  setup_lock
  load_state

  if [[ ${STATE_PHASE:-} == "complete" ]]; then
    run_post_install_verification || true
    print_already_complete
    if ((POSTCHECK_FAILED == 1)); then
      exit 1
    fi
    exit 0
  fi

  if ((DRY_RUN == 1)); then
    local dry_tx
    preflight_environment
    dry_tx="$(transaction_status || true)"
    if [[ ${STATE_PHASE:-} != "hardened" && $dry_tx != "armed" && $dry_tx != "confirmed" && $dry_tx != "rolling_back" && $dry_tx != "rollback_failed" ]]; then
      network_preflight_dry
    fi
    print_dry_run_plan
    exit 0
  fi

  if [[ -n ${STATE_PHASE:-} && $RESUME -eq 0 ]]; then
    die "Найден незавершённый запуск. Продолжите его командой: sudo ./setup.sh --resume"
  fi
  if [[ $RESUME -eq 1 && -z ${STATE_PHASE:-} ]]; then
    die "Нет состояния для --resume. Запустите sudo ./setup.sh без этого параметра."
  fi
  preflight_environment

  if [[ -z ${STATE_PHASE:-} ]]; then
    state_set phase "started"
    STATE_PHASE="started"
  fi

  local tx
  tx="$(transaction_status || true)"
  if [[ $tx == "rolled_back" || $tx == "failed" ]]; then
    if [[ ${STATE_PHASE:-} == "hardened" ]]; then
      state_set phase "verified"
      STATE_PHASE="verified"
    fi
  fi
  if [[ $tx == "confirmed" || $tx == "rolling_back" || $tx == "armed" || $tx == "rollback_failed" ]]; then
    resolve_and_maybe_finish_network
  elif [[ ${STATE_PHASE:-} == "hardened" ]]; then
    post_commit_stages
    exit 0
  fi

  install_prerequisites
  ensure_ssh_service
  network_preflight
  stage_admin
  verify_new_key_login "A" "$STATE_ADMIN" 0
  state_set phase "verified"
  STATE_PHASE="verified"

  transaction_prepare
  transaction_arm
  apply_ssh_hardening
  apply_network_hardening
  verify_new_key_login "B" "$STATE_ADMIN" 1
  transaction_confirm
  post_commit_stages
  exit 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
