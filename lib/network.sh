#!/usr/bin/env bash
# shellcheck shell=bash
# UFW policy and conservative sysctl hardening.

ufw_is_active() {
  local output
  command -v ufw >/dev/null 2>&1 || return 1
  output="$(LC_ALL=C ufw status 2>/dev/null || true)"
  [[ ${output%%$'\n'*} == "Status: active" ]]
}

configure_ufw() {
  local status_string mode tmp added port verbose
  section "Настройка UFW"

  status_string="$(LC_ALL=C ufw status 2>/dev/null || true)"
  if [[ ${status_string%%$'\n'*} == "Status: active" ]]; then
    die "UFW уже активен перед применением новой политики."
  fi
  added="$(LC_ALL=C ufw show added 2>/dev/null || true)"
  if grep -Eq '^ufw (allow|limit|deny|reject) ' <<<"$added"; then
    die "В UFW обнаружены существующие пользовательские правила."
  fi
  [[ -f /etc/default/ufw ]] || die "Не найден /etc/default/ufw."

  if ! grep -Eq '^IPV6=yes$' /etc/default/ufw; then
    mode="$(stat -c %a /etc/default/ufw)"
    tmp="$(mktemp)" || die "Не удалось создать временный файл для UFW."
    awk '
      BEGIN { done = 0 }
      /^[[:space:]]*IPV6=/ { print "IPV6=yes"; done = 1; next }
      { print }
      END { if (!done) print "IPV6=yes" }
    ' /etc/default/ufw >"$tmp" || {
      rm -f -- "$tmp"
      die "Не удалось обновить IPV6 в /etc/default/ufw."
    }
    chmod "$mode" "$tmp"
    mv -f -- "$tmp" /etc/default/ufw
  fi

  ufw default deny incoming >/dev/null || die "Не удалось задать UFW default deny incoming."
  ufw default allow outgoing >/dev/null || die "Не удалось задать UFW default allow outgoing."
  for port in $SSH_PORTS; do
    ufw allow "${port}/tcp" comment 'SSH (managed by server-setup)' >/dev/null || die "Не удалось разрешить SSH-порт ${port}/tcp."
  done
  ufw --force enable >/dev/null || die "Не удалось включить UFW."

  sleep 1
  if ! ufw_is_active; then
    die "UFW не стал активным."
  fi
  verbose="$(LC_ALL=C ufw status verbose 2>/dev/null || true)"
  for port in $SSH_PORTS; do
    if ! grep -Fq "${port}/tcp" <<<"$verbose"; then
      die "В активном UFW не найдено разрешение для SSH-порта ${port}/tcp."
    fi
  done
  ok "UFW активен: входящие запрещены по умолчанию, разрешены SSH-порты: $SSH_PORTS."
}

sysctl_key_exists() {
  local key="$1"
  [[ -e "/proc/sys/${key//./\/}" ]]
}

apply_sysctl_hardening() {
  local line key value old current backup_file content_file old_file applied
  section "Параметры ядра и сети"

  if ((IS_CONTAINER == 1)); then
    warn "Контейнер ($CONTAINER_TYPE): сетевые sysctl не применяются."
    return 0
  fi
  [[ -n ${TRANSACTION_BACKUP:-} && -d $TRANSACTION_BACKUP ]] || die "Нет каталога транзакции для резервной копии sysctl."
  [[ -f "$TEMPLATE_DIR/sysctl-99-zz-server-setup.conf" ]] || die "Отсутствует sysctl-шаблон."

  ensure_managed_target "$SYSCTL_FILE"
  backup_file="$TRANSACTION_BACKUP/sysctl-previous.tsv"
  content_file="$(mktemp)" || die "Не удалось создать временный sysctl-файл."
  printf '%s\n' '# Managed by new-server-configuration. Do not edit manually.' >"$content_file"
  old_file="$(mktemp)" || {
    rm -f "$content_file"
    die "Не удалось создать временный файл старых sysctl."
  }
  applied=0

  while IFS= read -r line || [[ -n $line ]]; do
    line="$(trim "$line")"
    [[ -z $line || $line == \#* ]] && continue
    [[ $line == *=* ]] || continue
    key="$(trim "${line%%=*}")"
    value="$(trim "${line#*=}")"
    [[ -n $key && -n $value ]] || continue
    key="$(trim "$key")"
    if ! sysctl_key_exists "$key"; then
      info "sysctl: ключ $key отсутствует в этом ядре, пропускаю."
      continue
    fi
    old="$(sysctl -n "$key" 2>/dev/null || true)"
    if [[ -z $old ]]; then
      warn "sysctl: не удалось прочитать старое значение $key, пропускаю."
      continue
    fi
    printf '%s\t%s\n' "$key" "$old" >>"$old_file"
    printf '%s = %s\n' "$key" "$value" >>"$content_file"
    applied=$((applied + 1))
  done <"$TEMPLATE_DIR/sysctl-99-zz-server-setup.conf"

  if ((applied == 0)); then
    rm -f -- "$content_file" "$old_file"
    warn "Ни один sysctl-ключ не применим к этому ядру."
    return 0
  fi

  chmod 0600 "$old_file"
  mv -f -- "$old_file" "$backup_file"
  atomic_write "$SYSCTL_FILE" 0644 <"$content_file"

  if ! sysctl -q -p "$SYSCTL_FILE"; then
    die "sysctl -p не смог применить параметры; транзакция будет откатана."
  fi

  while IFS= read -r line; do
    line="$(trim "$line")"
    if [[ -z $line || $line == \#* || $line != *=* ]]; then
      continue
    fi
    key="$(trim "${line%%=*}")"
    value="$(trim "${line#*=}")"
    current="$(sysctl -n "$key" 2>/dev/null || true)"
    if [[ "$current" != "$value" ]]; then
      die "sysctl $key не применился: ожидалось '$value', получено '$current'."
    fi
  done <"$content_file"
  rm -f -- "$content_file"

  ok "Применено консервативных sysctl-параметров: $applied. IP forwarding и IPv6 не отключались."
}

apply_network_hardening() {
  configure_ufw
  apply_sysctl_hardening
}
