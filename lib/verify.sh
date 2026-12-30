#!/usr/bin/env bash
# shellcheck shell=bash
# Mandatory fresh-login proof: one-time challenge plus sshd log confirmation.

auth_log_offset() {
  if [[ -r /var/log/auth.log ]]; then
    stat -c %s /var/log/auth.log 2>/dev/null || true
  fi
}

journal_available() {
  command -v journalctl >/dev/null 2>&1 && journalctl --no-pager -n 0 >/dev/null 2>&1
}

LOGIN_SOURCE_IP=""

login_line_to_ip() {
  local user="$1" line="$2" source_ip
  source_ip="${line#*Accepted publickey for "$user" from }"
  source_ip="${source_ip%% port *}"
  if [[ -z $source_ip || $source_ip == *" "* ]]; then
    return 1
  fi
  if [[ $source_ip =~ ^[0-9A-Fa-f:.]+$ ]]; then
    LOGIN_SOURCE_IP="$source_ip"
  else
    LOGIN_SOURCE_IP=""
  fi
  return 0
}

find_new_publickey_login() {
  local user="$1" epoch="$2" offset="$3" fingerprint="$4"
  local current_size new_size logs line
  LOGIN_SOURCE_IP=""
  [[ -n $fingerprint ]] || return 1

  if journal_available; then
    logs="$(journalctl --no-pager --since "@$epoch" -o cat \
      _COMM=sshd + _COMM=sshd-session 2>/dev/null \
      | grep -F "Accepted publickey for $user from ")" || true
    line="$(printf '%s\n' "$logs" | grep -F -- "$fingerprint" | tail -n 1)" || true
    if [[ -n $line ]] && login_line_to_ip "$user" "$line"; then
      return 0
    fi
  fi

  if [[ -r /var/log/auth.log ]]; then
    current_size="$(stat -c %s /var/log/auth.log 2>/dev/null || printf 0)"
    if [[ -z $offset || $current_size -lt $offset ]]; then
      offset=0
    fi
    new_size="$((offset + 1))"
    logs="$(tail -c "+$new_size" /var/log/auth.log 2>/dev/null \
      | grep -F "Accepted publickey for $user from ")" || true
    line="$(printf '%s\n' "$logs" | grep -F -- "$fingerprint" | tail -n 1)" || true
    if [[ -n $line ]] && login_line_to_ip "$user" "$line"; then
      return 0
    fi
  fi
  return 1
}

cleanup_gate_dir() {
  if [[ -n ${ACTIVE_GATE_DIR:-} && -d $ACTIVE_GATE_DIR ]]; then
    rm -rf -- "$ACTIVE_GATE_DIR"
  fi
  ACTIVE_GATE_DIR=""
}

# Args: label user require_transaction(0|1)
verify_new_key_login() {
  local label="$1" user="$2" require_transaction="$3"
  local token token_file gate_dir group attempt input offset epoch port ports fingerprint source_ip
  group="$(admin_primary_group "$user")"
  fingerprint="$(state_get admin_key_fingerprint)"
  [[ -n $fingerprint ]] || die "Не записан отпечаток ключа администратора. Невозможно привязать проверку входа к ключу."
  port="${SSH_PORT:-$STATE_SSH_PORT}"
  ports="${SSH_PORTS:-${STATE_SSH_PORTS:-$port}}"
  [[ -n $port ]] || die "Неизвестен порт SSH для проверки входа."
  [[ -n $group ]] || die "Не удалось определить группу пользователя $user."

  if ! journal_available && [[ ! -r /var/log/auth.log ]]; then
    die "Недоступны ни journald, ни /var/log/auth.log. Нельзя подтвердить вход по журналу SSH."
  fi
  if ((require_transaction == 1)); then
    if [[ $(transaction_status) != "armed" ]]; then
      die "Сторожевой таймер уже не активен (состояние: $(transaction_status)). Проверьте журнал отката."
    fi
  fi

  gate_dir="$(mktemp -d "${CHALLENGE_PREFIX}.XXXXXX")"
  chmod 0711 "$gate_dir"
  ACTIVE_GATE_DIR="$gate_dir"
  attempt=0

  while true; do
    attempt="$((attempt + 1))"
    epoch="$(date +%s)"
    offset="$(auth_log_offset)"
    token="$(random_token)"
    token_file="$gate_dir/challenge-$attempt"
    umask 077
    printf '%s\n' "$token" >"$token_file" || die "Не удалось создать одноразовую проверку."
    chown "$user:$group" "$token_file" || die "Не удалось назначить владельца проверки."
    chmod 0400 "$token_file"

    section "Проверка нового входа $label"
    {
      printf 'Текущий SSH-сеанс НЕ закрывайте. Откройте отдельный терминал и выполните новый вход по ключу:\n\n'
      if [[ $ports == *" "* ]]; then
        printf 'SSH слушает несколько портов: %s. В примере указан %s; подставьте тот, через который вы реально входите.\n\n' "$ports" "$port"
      fi
      printf '  ssh -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \\\n'
      printf '      -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \\\n'
      printf '      -o ControlMaster=no -o ControlPath=none \\\n'
      printf '      -i ~/.ssh/id_ed25519 -p %s %s@<адрес-сервера>\n\n' "$port" "$user"
      printf 'Замените путь к приватному ключу и адрес сервера на свои. Затем в новом сеансе выполните:\n\n'
      printf '  cat %s\n\n' "$token_file"
      printf 'Введите полученный код здесь. Установщик не показывает код и не принимает текущий сеанс как доказательство.\n'
    } >&2

    while true; do
      if ! read -r -p "Одноразовый код из нового SSH-сеанса: " input; then
        die "Ввод прерван."
      fi
      input="$(trim "$input")"
      if [[ $input == "$token" ]]; then
        break
      fi
      warn "Код не совпал. Повторите ввод (код можно прочитать в новом SSH-сеансе)."
    done

    if find_new_publickey_login "$user" "$epoch" "$offset" "$fingerprint"; then
      source_ip="$LOGIN_SOURCE_IP"
      if [[ -n $source_ip ]]; then
        info "Журнал подтверждает новый вход по ключу $fingerprint для $user с $source_ip."
      else
        info "Журнал подтверждает новый вход по ключу $fingerprint для $user."
      fi
      break
    fi

    warn "Код прочитан, но в журнале нет нового Accepted publickey для $user. Вероятно, сеанс был открыт до проверки или SSH переиспользовал соединение (мультиплексирование)."
    warn "Откройте действительно новый SSH-сеанс; будет создан новый одноразовый код."
    rm -f -- "$token_file"
    if ((require_transaction == 1)) && [[ $(transaction_status) != "armed" ]]; then
      die "Сторожевой таймер уже откатил сетевые настройки. Проверьте журнал $LOG_DIR/rollback.log."
    fi
  done

  cleanup_gate_dir
  if ((require_transaction == 1)); then
    if [[ $(transaction_status) != "armed" ]]; then
      die "Транзакция уже не активна после проверки входа. Доступ мог быть откатан."
    fi
    if [[ -n ${source_ip:-} ]]; then
      state_set admin_ip "$source_ip"
    fi
  fi
  ok "Вход $label подтверждён: пользователь $user, метод publickey, ключ $fingerprint, журнал проверен."
}
