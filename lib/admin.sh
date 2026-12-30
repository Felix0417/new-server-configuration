#!/usr/bin/env bash
# shellcheck shell=bash
# New administrator account, password, sudo and public key installation.

admin_home() {
  getent passwd "$1" 2>/dev/null | awk -F: 'NR == 1 {print $6}' || true
}

admin_primary_group() {
  id -gn "$1" 2>/dev/null || true
}

prompt_admin_username() {
  local candidate
  while true; do
    prompt_line candidate "Имя нового администратора" "admin"
    if ! valid_username "$candidate"; then
      warn "Имя должно состоять из строчных латинских букв, цифр, _ и -, начинаться с буквы или _ и не быть root."
      continue
    fi
    if id "$candidate" >/dev/null 2>&1; then
      warn "Пользователь $candidate уже существует. Выберите другое имя."
      continue
    fi
    printf '%s' "$candidate"
    return 0
  done
}

ensure_admin_password() {
  local admin="$1" status
  section "Пароль администратора"
  status="$(LC_ALL=C passwd -S "$admin" 2>/dev/null || true)"
  if [[ ${status:0:2} == "P " || $(awk '{print $2}' <<<"$status") == "P" ]]; then
    info "Пароль для $admin уже установлен; повторный ввод не требуется."
    return 0
  fi

  info "Задайте пароль для $admin. Он нужен для sudo и локальной консоли, но не для SSH. Пароль не будет сохранён скриптом."
  if ! passwd "$admin"; then
    die "Пароль не установлен. Повторный запуск с --resume позволит продолжить."
  fi
  status="$(LC_ALL=C passwd -S "$admin" 2>/dev/null || true)"
  if [[ $(awk '{print $2}' <<<"$status") != "P" ]]; then
    die "Учётная запись $admin не получила пароль (состояние: $status)."
  fi
  ok "Пароль установлен."
}

sudo_grants_root() {
  local admin="$1" output
  if ! output="$(LC_ALL=C sudo -l -U "$admin" 2>&1)"; then
    return 1
  fi
  grep -Eq '\(ALL[[:space:]]*:[[:space:]]*ALL\)[[:space:]]+ALL|\(ALL\)[[:space:]]+ALL' <<<"$output"
}

create_sudo_dropin() {
  local admin="$1" file tmp
  file="/etc/sudoers.d/90-server-setup-$admin"
  tmp="$(mktemp /etc/sudoers.d/.server-setup.XXXXXX)" || die "Не удалось создать временный sudoers-файл."
  if ! printf '%s ALL=(ALL:ALL) ALL\n' "$admin" >"$tmp"; then
    rm -f -- "$tmp"
    die "Не удалось записать sudoers-файл."
  fi
  chmod 0440 "$tmp"
  if ! visudo -cf "$tmp" >/dev/null 2>&1; then
    rm -f -- "$tmp"
    die "Новый sudoers-файл не прошёл visudo; права root не выданы."
  fi
  mv -f -- "$tmp" "$file"
  chmod 0440 "$file"
  info "Создан sudoers-drop-in $file."
}

ensure_admin_sudo() {
  local admin="$1" sudo_output
  section "Права sudo"

  if getent group sudo >/dev/null 2>&1; then
    local groups
    groups=" $(id -nG "$admin") "
    if [[ $groups != *" sudo "* ]]; then
      usermod -aG sudo "$admin"
    fi
  fi

  if ! sudo_grants_root "$admin"; then
    info "Штатная группа sudo не даёт подтверждённых прав; создаю отдельный валидированный drop-in."
    create_sudo_dropin "$admin"
  fi
  if ! sudo_grants_root "$admin"; then
    die "Не удалось подтвердить, что $admin может выполнять команды через sudo."
  fi

  sudo_output="$(LC_ALL=C sudo -l -U "$admin" 2>&1)"
  if grep -Eq 'NOPASSWD|!authenticate' <<<"$sudo_output"; then
    die "Для $admin обнаружен NOPASSWD или !authenticate. Скрипт не выдаёт root-доступ без пароля; уберите это правило вручную и запустите снова."
  fi

  ok "$admin получает root-полномочия через sudo с паролем; второй UID 0 не создаётся."
}

ensure_admin_key() {
  local admin="$1" home group key_file fingerprint bits stored_fp key_fps
  home="$(admin_home "$admin")"
  group="$(admin_primary_group "$admin")"
  [[ -n $home && -d $home ]] || die "Не найден домашний каталог пользователя $admin."
  if [[ -L "$home/.ssh" || -L "$home/.ssh/authorized_keys" ]]; then
    die "Симлинки в $home/.ssh не поддерживаются. Проверьте каталог вручную."
  fi
  install -d -m 0700 -o "$admin" -g "$group" "$home/.ssh"
  key_file="$home/.ssh/authorized_keys"
  if [[ ! -e $key_file ]]; then
    install -m 0600 -o "$admin" -g "$group" /dev/null "$key_file"
  fi
  chown "$admin:$group" "$key_file"
  chmod 0600 "$key_file"

  stored_fp="$(state_get admin_key_fingerprint)"
  if [[ -s $key_file ]] && ssh-keygen -lf "$key_file" >/dev/null 2>&1; then
    key_fps="$(ssh-keygen -lf "$key_file" 2>/dev/null || true)"
    if [[ -z $stored_fp ]] || ! grep -Fq -- "$stored_fp" <<<"$key_fps"; then
      die "В $key_file есть ключ(и), не совпадающие с отпечатком, записанным установщиком. Удалите посторонние ключи вручную и повторите --resume."
    fi
    if [[ $(grep -c . <<<"$key_fps") -gt 1 ]]; then
      die "В $key_file несколько ключей. Установщик разрешает только записанный ключ; удалите лишние вручную и повторите --resume."
    fi
    info "Записанный ключ уже установлен; новый ключ не запрашивается."
    chmod 0700 "$home/.ssh"
    chmod 0600 "$key_file"
    return 0
  fi

  info "Вставьте одну строку публичного ключа (например, содержимое ~/.ssh/id_ed25519.pub на вашем компьютере)."
  warn "Никогда не вставляйте приватный ключ. Ввод скрыт; скрипт проверит ключ и покажет только отпечаток."
  while true; do
    local key_line rc
    read -r -s -p "Публичный ключ: " key_line || die "Ввод прерван."
    printf '\n'
    key_line="$(trim "$key_line")"
    if [[ -z $key_line ]]; then
      warn "Ключ обязателен. Нажмите Ctrl-C, чтобы остановиться и сгенерировать его локально."
      continue
    fi
    rc=0
    validate_public_key "$key_line" || rc=$?
    if ((rc == 0)); then
      break
    elif ((rc == 2)); then
      warn "Это похоже на приватный ключ. Ввод остановлен; приватный ключ не принят и не записан."
      while IFS= read -r -t 0.2 _; do :; done || true
      die "Если приватный ключ попал в буфер обмена или лог терминала, немедленно выполните ротацию ключа."
    else
      warn "Некорректный публичный ключ. Нужна одна строка ssh-ed25519/ecdsa/ssh-rsa (RSA >= 3072) без опций."
    fi
  done
  key_line="$VALID_KEY_LINE"
  fingerprint="$VALID_KEY_FINGERPRINT"
  bits="$VALID_KEY_BITS"
  state_set admin_key_fingerprint "$fingerprint"

  if grep -Fq -- "$VALID_KEY_BLOB" "$key_file"; then
    ok "Такой ключ уже установлен (отпечаток $fingerprint)."
  else
    if [[ -s $key_file && -n $(tail -c 1 -- "$key_file" 2>/dev/null || true) ]]; then
      printf '\n' >>"$key_file"
    fi
    printf '%s\n' "$key_line" >>"$key_file"
    ok "Ключ установлен: $fingerprint ($bits бит)."
  fi
  chown "$admin:$group" "$key_file"
  chmod 0600 "$key_file"
  chmod 0700 "$home/.ssh"
  if command -v restorecon >/dev/null 2>&1; then
    restorecon -R "$home/.ssh" >/dev/null 2>&1 || true
  fi
}

stage_admin() {
  local admin shell
  section "Новый администратор"

  admin="${STATE_ADMIN:-}"
  if [[ -n $admin ]]; then
    valid_username "$admin" || die "В состоянии сохранено недопустимое имя администратора."
    id "$admin" >/dev/null 2>&1 || die "В состоянии указан $admin, но такой учётной записи нет."
    info "Продолжаю для ранее созданного администратора $admin."
  else
    admin="$(prompt_admin_username)"
    useradd --create-home --shell /bin/bash -- "$admin" || die "Не удалось создать пользователя $admin."
    STATE_ADMIN="$admin"
    state_set admin "$admin"
    ok "Пользователь $admin создан."
  fi

  shell="$(getent passwd "$admin" | awk -F: '{print $7}')"
  if [[ -z $shell || $shell =~ (nologin|false)$ ]]; then
    die "У $admin нет интерактивной оболочки ($shell)."
  fi

  ensure_admin_password "$admin"
  ensure_admin_sudo "$admin"
  ensure_admin_key "$admin"
  state_set phase "admin"
}
