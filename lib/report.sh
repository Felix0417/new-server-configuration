#!/usr/bin/env bash
# shellcheck shell=bash
# Final report and safe recovery hints.

print_next_steps() {
  local admin="${STATE_ADMIN:-admin}" port ports
  port="${SSH_PORT:-${STATE_SSH_PORT:-22}}"
  ports="${SSH_PORTS:-${STATE_SSH_PORTS:-$port}}"
  cat <<EOF

Следующие шаги:
  1. Не закрывайте текущий SSH-сеанс, пока не проверите вход в новом.
  2. Новый вход администратора (SSH-порты: ${ports}):
       ssh -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
           -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
           -i ~/.ssh/id_ed25519 -p ${port} ${admin}@<адрес-сервера>
  3. Автоматическая проверка после установки уже выполнена.
     Повторить при необходимости: sudo tests/acceptance/verify.sh
  4. Если установщик сообщил о необходимости перезагрузки, перезагрузите сервер
     и повторите вход по ключу. После перезагрузки проверьте, что парольный SSH
     и root-login по-прежнему запрещены.
  5. Сохраните доступ к консоли провайдера. Удалённый вход по паролю закрыт.

Подробности, восстановление и приёмочный чек-лист — в README.md,
docs/RECOVERY.md и docs/TESTING.md.
EOF
}

print_summary() {
  local admin="${STATE_ADMIN:-<не создан>}" backup autocheck=""
  backup="$(state_get backup_network)"
  if ((POSTCHECK_RAN == 1)); then
    if ((POSTCHECK_FAILED == 1)); then
      autocheck="есть замечания (см. выше)"
    else
      autocheck="пройдена"
    fi
  fi
  cat <<EOF

Итог настройки:
  Администратор:       ${admin} (sudo с паролем; отдельный UID 0 не создавался)
  SSH-порты:           ${SSH_PORTS:-${STATE_SSH_PORTS:-${SSH_PORT:-не определены}}}
  SSH-политика:        /etc/ssh/sshd_config.d/00-server-setup.conf
  cloud-init:          /etc/cloud/cloud.cfg.d/99-server-setup-ssh.cfg (если установлен)
  UFW:                 deny incoming, allow outgoing; открыт только SSH
  Fail2ban:            jail sshd, banaction=ufw
  Автообновления:      unattended-upgrades, автоперезагрузка выключена
  Резервная копия:     ${backup:-/var/backups/server-setup/}
  Лог установки:       /var/log/server-setup/install.log
  Лог отката:          /var/log/server-setup/rollback.log
EOF
  if ((POSTCHECK_RAN == 1)); then
    printf '  Автопроверка:        %s\n' "$autocheck"
  fi
  print_next_steps
}

print_already_complete() {
  printf 'Установка уже завершена.%s
' "$(
    if [[ -n ${STATE_ADMIN:-} ]]; then
      printf ' Администратор: %s.' "$STATE_ADMIN"
    fi
  )"
  print_summary
}

print_failure_recovery_hint() {
  cat >&2 <<'EOF'

Если доступ по SSH потерян:
  - используйте консоль/средства восстановления провайдера;
  - проверьте /var/log/server-setup/install.log и rollback.log;
  - при сработавшем стороже команда отката уже вернула прежние сетевые настройки;
  - не удаляйте резервные копии в /var/backups/server-setup до подтверждения доступа.
EOF
}
