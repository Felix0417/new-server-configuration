#!/usr/bin/env bash
# shellcheck shell=bash
# System updates, base packages, SSH service and unattended updates.

install_prerequisites() {
  local -a apt_options=(
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
    -o DPkg::Lock::Timeout=120
  )
  section "Обновление системы и установка пакетов"

  run_logged env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
    NEEDRESTART_MODE=l apt-get "${apt_options[@]}" update
  run_logged env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
    NEEDRESTART_MODE=l apt-get -y "${apt_options[@]}" full-upgrade
  run_logged env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
    NEEDRESTART_MODE=l apt-get -y "${apt_options[@]}" install \
    openssh-server openssh-client iproute2 sudo ufw fail2ban python3-systemd unattended-upgrades needrestart

  require_command ssh
  require_command ssh-keygen
  require_command sudo
  require_command ufw
  require_command fail2ban-client
  require_command visudo
  require_command systemctl

  if [[ -f /var/run/reboot-required ]]; then
    warn "Обновление установило ядро/библиотеки, требующие перезагрузки. Перезагрузку рекомендуется выполнить после завершения проверки входа по ключу."
  fi
  ok "Система обновлена, базовые пакеты установлены."
}

assert_security_packages_installed() {
  local command_name
  for command_name in ssh ssh-keygen ss sudo ufw fail2ban-client visudo systemctl; do
    require_command "$command_name"
  done
  get_sshd_binary >/dev/null 2>&1 || die "Не найдена команда sshd."
}

ssh_listener_pid_is_sshd() {
  local pid="${1:-}" exe uid sshd_bin sshd_real
  [[ $pid =~ ^[0-9]+$ ]] || return 1
  sshd_bin="$(get_sshd_binary 2>/dev/null || true)"
  [[ -n $sshd_bin ]] || return 1
  sshd_real="$(readlink -f -- "$sshd_bin" 2>/dev/null || printf '%s' "$sshd_bin")"
  exe="$(readlink -- "/proc/$pid/exe" 2>/dev/null || true)"
  exe="${exe% (deleted)}"
  [[ $exe == "$sshd_real" || $exe == "$sshd_bin" ]] || return 1
  uid="$(awk '/^Uid:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)"
  [[ $uid == "0" ]]
}

# Returns every TCP port on which sshd/systemd actually accepts SSH connections.
# A single Port line is not sufficient: ListenAddress, SSHD_OPTS and ssh.socket
# can all change the effective set.  Listener PIDs are checked against the real
# sshd executable; a process merely named sshd must not open a firewall port.
read_ssh_ports() {
  local ss_output line addr port socket_output pid listener_ok pids
  local -a ports=()

  command -v ss >/dev/null 2>&1 || return 1
  ss_output="$(ss -ltnpH 2>/dev/null || true)"
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    if [[ $line == *'users:(("sshd'* ]]; then
      listener_ok=0
      pids="$(grep -oE 'pid=[0-9]+' <<<"$line" | cut -d= -f2 || true)"
      while IFS= read -r pid; do
        if [[ -n $pid ]] && ssh_listener_pid_is_sshd "$pid"; then
          listener_ok=1
          break
        fi
      done < <(printf '%s\n' "$pids")
      if ((listener_ok == 1)); then
        addr="$(awk '{print $4}' <<<"$line")"
        port="${addr##*:}"
        if [[ $port =~ ^[0-9]+$ ]] && ((port >= 1 && port <= 65535)); then
          ports+=("$port")
        fi
      fi
    fi
  done <<<"$ss_output"

  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    socket_output="$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)"
    [[ -n $socket_output ]] || return 1
    while IFS= read -r port; do
      if [[ $port =~ ^[0-9]+$ ]] && ((port >= 1 && port <= 65535)); then
        ports+=("$port")
      fi
    done < <(grep -oE '(\[[0-9A-Fa-f:]+\]|[0-9.]+):[0-9]+' <<<"$socket_output" | sed 's/.*://')
  fi

  if ((${#ports[@]} == 0)); then
    return 1
  fi
  mapfile -t ports < <(printf '%s\n' "${ports[@]}" | sort -n -u)
  local joined=""
  printf -v joined '%s ' "${ports[@]}"
  printf '%s' "${joined% }"
}

configure_ssh_ports() {
  local list port
  list="$(read_ssh_ports)" || die "Не удалось определить фактические SSH-порты (sshd/ssh.socket)."
  for port in $list; do
    if [[ ! $port =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
      die "Некорректный SSH-порт: $port."
    fi
  done
  SSH_PORTS="$list"
  SSH_PORT="${list%% *}"
  state_set ssh_ports "$SSH_PORTS"
  state_set ssh_port "$SSH_PORT"
  if [[ $SSH_PORTS == *" "* ]]; then
    ok "SSH слушает несколько портов: $SSH_PORTS."
  else
    ok "SSH слушает порт $SSH_PORT."
  fi
}

active_ssh_unit() {
  if systemctl is-active --quiet ssh.service 2>/dev/null; then
    printf 'ssh.service'
  elif systemctl is-active --quiet sshd.service 2>/dev/null; then
    printf 'sshd.service'
  elif systemctl is-active --quiet ssh.socket 2>/dev/null; then
    printf 'ssh.socket'
  fi
}

ensure_ssh_service() {
  local unit
  section "Проверка SSH-сервиса"

  unit="$(active_ssh_unit)"
  if [[ -z $unit ]]; then
    if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
      systemctl start ssh.socket || die "Не удалось запустить ssh.socket."
    elif systemctl is-enabled --quiet ssh.service 2>/dev/null; then
      systemctl start ssh.service || die "Не удалось запустить ssh.service."
    elif systemctl cat ssh.service >/dev/null 2>&1; then
      systemctl enable --now ssh.service || die "Не удалось включить ssh.service."
    elif systemctl cat ssh.socket >/dev/null 2>&1; then
      systemctl enable --now ssh.socket || die "Не удалось включить ssh.socket."
    elif systemctl cat sshd.service >/dev/null 2>&1; then
      systemctl enable --now sshd.service || die "Не удалось включить sshd.service."
    else
      die "Не найден systemd-unit SSH. Установите и включите openssh-server вручную."
    fi
    unit="$(active_ssh_unit)"
  fi
  [[ -n $unit ]] || die "SSH-сервис не активен."

  if ! systemctl is-enabled --quiet ssh.socket 2>/dev/null && ! systemctl is-enabled --quiet ssh.service 2>/dev/null && ! systemctl is-enabled --quiet sshd.service 2>/dev/null; then
    systemctl enable "$unit" >/dev/null 2>&1 || die "SSH активен, но не включён в автозагрузку. Не удалось включить $unit."
  fi

  configure_ssh_ports
  ok "SSH активен ($unit)."
}

configure_unattended_upgrades() {
  local dump noncomment
  section "Автоматические обновления безопасности"

  [[ -f "$TEMPLATE_DIR/apt-99-server-setup-periodic" ]] || die "Отсутствует шаблон периодических обновлений."
  [[ -f "$TEMPLATE_DIR/apt-99-server-setup-unattended" ]] || die "Отсутствует шаблон unattended-upgrades."

  ensure_managed_target "$APT_PERIODIC_FILE"
  ensure_managed_target "$APT_UNATTENDED_FILE"
  atomic_write "$APT_PERIODIC_FILE" 0644 <"$TEMPLATE_DIR/apt-99-server-setup-periodic"
  atomic_write "$APT_UNATTENDED_FILE" 0644 <"$TEMPLATE_DIR/apt-99-server-setup-unattended"

  dump="$(apt-config dump)"
  if ! grep -Fq 'APT::Periodic::Unattended-Upgrade "1";' <<<"$dump"; then
    die "Автоматические обновления не включились (APT::Periodic::Unattended-Upgrade)."
  fi
  if ! grep -Fq 'Unattended-Upgrade::Automatic-Reboot "false";' <<<"$dump"; then
    die "Не удалось запретить автоматическую перезагрузку."
  fi

  if systemctl list-unit-files apt-daily-upgrade.timer >/dev/null 2>&1; then
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || die "Не удалось включить таймеры apt-daily."
  else
    die "Не найдены штатные таймеры apt-daily/apt-daily-upgrade."
  fi

  noncomment=""
  if [[ -f /etc/apt/apt.conf.d/50unattended-upgrades ]]; then
    noncomment="$(grep -Ev '^[[:space:]]*//' /etc/apt/apt.conf.d/50unattended-upgrades 2>/dev/null || true)"
  fi
  if [[ -z $noncomment ]] || ! grep -Eiq 'security|Debian-Security' <<<"$noncomment"; then
    warn "Не удалось подтвердить, что штатный конфиг unattended-upgrades содержит origin безопасности. Проверьте /etc/apt/apt.conf.d/50unattended-upgrades."
  fi

  ok "Автоматические обновления безопасности включены; автоматическая перезагрузка запрещена."
}

reboot_required() {
  [[ -f /var/run/reboot-required ]]
}
