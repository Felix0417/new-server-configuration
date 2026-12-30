#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034
# Read-only preflight checks and operator acknowledgements.

print_listeners() {
  if command -v ss >/dev/null 2>&1; then
    info "Прослушиваемые локальные порты (до включения firewall):"
    ss -lntu 2>/dev/null | sed 's/^/    /' || true
  fi
}

print_login_accounts() {
  info "Учётные записи с оболочкой входа:"
  awk -F: '$7 !~ /(nologin|false)$/ {printf "    %s (uid %s, shell %s)\n", $1, $3, $7}' /etc/passwd
}

preflight_environment() {
  local required_command free_mb
  section "Предварительная проверка"

  detect_os
  if ! check_supported_os; then
    die "Поддерживаются только Debian 13, Ubuntu 24.04 LTS и Ubuntu 26.04 LTS. Обнаружено: ${OS_ID:-unknown} ${OS_VERSION:-unknown}."
  fi
  ok "ОС: ${OS_ID} ${OS_VERSION}"

  if [[ ! -d /run/systemd/system ]] || ! command -v systemctl >/dev/null 2>&1; then
    die "Нужна система с systemd. Контейнеры без systemd не поддерживаются."
  fi
  for required_command in apt-get dpkg awk sed grep install flock systemd-run timeout; do
    require_command "$required_command"
  done

  free_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
  if [[ -n $free_mb && $free_mb -lt 512 ]]; then
    die "Недостаточно свободного места на /: ${free_mb} МБ (нужно не менее 512 МБ)."
  fi

  detect_container
  if ((IS_CONTAINER == 1)); then
    warn "Обнаружен контейнер ($CONTAINER_TYPE). Сетевые sysctl будут пропущены; UFW может не работать без NET_ADMIN."
  fi

  info "Сервер: $(hostname -f 2>/dev/null || hostname 2>/dev/null || printf unknown)"
  print_listeners
  print_login_accounts

  if command -v cloud-init >/dev/null 2>&1; then
    info "cloud-init обнаружен: проверю, чтобы он не вернул парольный SSH после перезагрузки."
  else
    info "cloud-init не обнаружен."
  fi

  if command -v ufw >/dev/null 2>&1; then
    info "Текущий UFW:"
    LC_ALL=C ufw status 2>/dev/null | sed 's/^/    /' || true
  fi

  if [[ -S /var/run/docker.sock ]] || systemctl is-active --quiet docker 2>/dev/null; then
    warn "Docker активен: опубликованные порты контейнеров могут обходить UFW. Ограничения UFW не защищают такие порты."
    if ((DRY_RUN == 0)); then
      confirm "Вы понимаете ограничение UFW при Docker и хотите продолжить?" n || die "Остановлено: сначала спланируйте правила для Docker-портов."
    fi
  fi

  if ((DRY_RUN == 1)); then
    return 0
  fi

  warn "Текущий SSH-сеанс нельзя закрывать до конца проверки. Держите открытой консоль/средства восстановления провайдера; перед запуском желательно сделать снимок VPS."
  confirm "Консоль или средства восстановления провайдера доступны, текущий сеанс не будет закрыт?" n || die "Остановлено: без альтернативного доступа нельзя безопасно менять SSH и firewall."
}

network_preflight_dry() {
  local status_string effective added allowed_lists keys_file
  section "Read-only проверка сети (dry-run)"

  command -v systemd-run >/dev/null 2>&1 || die "Не найдена команда systemd-run: сторожевой таймер отката не сможет работать."

  if get_sshd_binary >/dev/null 2>&1; then
    LC_ALL=C sshd -t || die "Текущий sshd не проходит sshd -t."
    effective="$(sshd_effective)" || die "Не удалось получить эффективную конфигурацию sshd."
    if ! grep -Eiq '^pubkeyauthentication yes$' <<<"$effective"; then
      die "В текущем sshd выключен вход по ключу (PubkeyAuthentication no)."
    fi
    keys_file="$(awk '$1 == "authorizedkeysfile" {print}' <<<"$effective")"
    if [[ $keys_file != *".ssh/authorized_keys"* ]]; then
      die "AuthorizedKeysFile не включает .ssh/authorized_keys."
    fi
    allowed_lists="$(grep -Eis '^[[:space:]]*(AllowUsers|AllowGroups|DenyUsers|DenyGroups)[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true)"
    if [[ -n $allowed_lists ]] || grep -Eq '^(allowusers|allowgroups|denyusers|denygroups)[[:space:]]' <<<"$effective"; then
      die "В sshd уже есть ограничивающие списки пользователей."
    fi
    if grep -RhsE '^[[:space:]]*Match[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -E '.' >/dev/null; then
      die "Найден нестандартный Match-блок sshd."
    fi
    if ssh_include_adds_port_or_key_settings; then
      die "Добавление Include активирует Port/ListenAddress/AddressFamily/AuthorizedKeysFile из drop-in; полный запуск остановится."
    fi
    info "Проверка текущего sshd пройдена."
  else
    warn "sshd пока не установлен: полный запуск установит его и повторит проверки."
  fi

  if command -v ufw >/dev/null 2>&1; then
    status_string="$(LC_ALL=C ufw status 2>/dev/null || true)"
    if [[ ${status_string%%$'\n'*} == "Status: active" ]]; then
      die "UFW уже активен; полный запуск остановится, не перезаписывая политику."
    fi
    added="$(LC_ALL=C ufw show added 2>/dev/null || true)"
    if grep -Eq '^ufw (allow|limit|deny|reject) ' <<<"$added"; then
      die "В UFW уже есть пользовательские правила; полный запуск остановится."
    fi
  else
    info "UFW пока не установлен: полный запуск установит его и повторит проверку."
  fi

  print_listeners
}

network_preflight() {
  local status_string effective added allowed_lists keys_file
  section "Проверка готовности сети и firewall"

  require_command systemd-run
  require_command ufw
  require_command ss
  get_sshd_binary >/dev/null 2>&1 || die "Не найдена команда sshd."
  require_command visudo
  require_command fail2ban-client

  LC_ALL=C sshd -t || die "Текущий /etc/ssh/sshd_config не проходит sshd -t. Исправьте его до запуска."
  if ssh_include_adds_port_or_key_settings; then
    die "В /etc/ssh/sshd_config.d есть Port/ListenAddress/AddressFamily/AuthorizedKeysFile, но основной sshd_config не подключает этот каталог. Автоматическое добавление Include изменило бы порты или путь к ключам; подключите Include вручную и проверьте вход."
  fi
  configure_ssh_ports

  effective="$(sshd_effective)" || die "Не удалось получить эффективную конфигурацию sshd."
  if ! grep -Eiq '^pubkeyauthentication yes$' <<<"$effective"; then
    die "В текущем sshd выключена вход по ключу (PubkeyAuthentication no). Включите её вручную: скрипт не должен менять это до проверки входа."
  fi
  keys_file="$(awk '$1 == "authorizedkeysfile" {print}' <<<"$effective")"
  if [[ $keys_file != *".ssh/authorized_keys"* ]]; then
    die "Текущий AuthorizedKeysFile не включает .ssh/authorized_keys; проверка нового ключа невозможна без ручной правки sshd."
  fi
  allowed_lists="$(grep -Eis '^[[:space:]]*(AllowUsers|AllowGroups|DenyUsers|DenyGroups)[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true)"
  if [[ -n $allowed_lists ]] || grep -Eq '^(allowusers|allowgroups|denyusers|denygroups)[[:space:]]' <<<"$effective"; then
    die "В sshd уже есть AllowUsers/AllowGroups/DenyUsers/DenyGroups. Автоматически объединять их с AllowUsers нового администратора небезопасно: настройте вручную."
  fi

  if grep -RhsE '^[[:space:]]*Match[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -E '.' >/dev/null; then
    die "Найден нестандартный Match-блок sshd. Скрипт не будет объединять его с новой политикой автоматически; настройте вручную или удалите блок."
  fi

  if command -v ufw >/dev/null 2>&1; then
    status_string="$(LC_ALL=C ufw status 2>/dev/null || true)"
    if [[ ${status_string%%$'\n'*} == "Status: active" ]]; then
      die "UFW уже активен. Скрипт не перезаписывает существующую политику firewall; настройте её вручную."
    fi
    added="$(LC_ALL=C ufw show added 2>/dev/null || true)"
    if grep -Eq '^ufw (allow|limit|deny|reject) ' <<<"$added"; then
      die "В UFW уже есть пользовательские правила. Скрипт не будет добавлять свою политику поверх них."
    fi
  fi

  if ! timeout 15 systemd-run --quiet --collect --wait --unit="server-setup-probe-$$" /bin/true; then
    die "Не удалось запустить проверочный systemd-run: сторожевой таймер отката может не работать. Изменения не вносились."
  fi

  print_listeners
  warn "UFW закроет все входящие соединения, кроме SSH (порты: ${SSH_PORTS}). Дополнительные сервисы нужно будет открывать отдельными правилами ufw allow."
  confirm "Продолжить с такой политикой firewall?" n || die "Остановлено до настройки списка разрешённых сервисов."

  info "Текущий UFW неактивен и не содержит пользовательских правил; можно создавать новую политику."
}

print_dry_run_plan() {
  section "Режим --dry-run: изменения не вносятся"
  cat <<'EOF'
Будут выполнены следующие действия:

  1. apt-get update/full-upgrade; установка openssh-server, sudo, ufw,
     fail2ban, unattended-upgrades, needrestart.
  2. Создание нового администратора с паролем и sudo (без второго UID 0),
     установка проверенного публичного ключа.
  3. Обязательная проверка нового входа по ключу (gate A):
     публичный ключ + журнал sshd + одноразовая загадка.
  4. Управляемый sshd-drop-in: только publickey, без root и паролей,
     AllowUsers только для нового администратора; UFW с deny incoming;
     консервативные sysctl без изменения IP forwarding и IPv6.
  5. Сторожевой systemd-таймер на 30 минут; обязательная проверка
     нового входа (gate B); автоматический откат сетевых настроек до неё.
  6. fail2ban с banaction=ufw и автоматические обновления безопасности.

Пароль и приватный ключ нигде не сохраняются. Без реального VPS/VM
приёмочные проверки входа и firewall не выполняются.
EOF
}
