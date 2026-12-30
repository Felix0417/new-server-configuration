# Защита нового сервера Debian/Ubuntu

Интерактивный установщик для первого запуска свежего VPS: обновляет систему, создаёт отдельного администратора, закрывает SSH для паролей и root, настраивает UFW, sysctl, fail2ban и автоматические обновления. Поддерживаются Debian 13 и Ubuntu 24.04/26.04 LTS.

> **Статус проверки.** Юнит-тесты, ShellCheck и `shfmt` проходят. 30–31.12.2026 установщик проверен на живом сервере Ubuntu 26.04 LTS: установка, проверки входа A/B, UFW, fail2ban, sudo, sysctl и acceptance-аудитор (20/20) прошли. Владелец сервера подтвердил вход финальным ключом. Не проверялись перезагрузка, срабатывание boot-guard/отката, новые SSH-лимиты, автопроверка после установки и bootstrap на живом сервере. Полный чек-лист — в [docs/TESTING.md](docs/TESTING.md).

## Содержание

- [Что делает скрипт](#что-делает-скрипт)
- [Что скрипт не делает](#что-скрипт-не-делает)
- [Требования](#требования)
- [Быстрый старт](#быстрый-старт)
- [SSH-политика](#ssh-политика)
- [Две проверки входа](#две-проверки-входа)
- [После установки](#после-установки)
- [Если что-то пошло не так](#если-что-то-пошло-не-так)
- [Файлы и резервные копии](#файлы-и-резервные-копии)
- [Устанавливаемые компоненты](#устанавливаемые-компоненты)
- [Тестирование](#тестирование)
- [Что можно добавить](#что-можно-добавить)
- [Источники](#источники)

## Что делает скрипт

1. Проверяет ОС, systemd, права, свободное место, sshd, UFW, Docker, пользователей и активные сервисы.
2. Обновляет систему и устанавливает пакеты из штатных репозиториев.
3. Создаёт администратора, задаёт пароль и выдаёт sudo с паролем. Второй UID 0 не создаётся.
4. Устанавливает публичный SSH-ключ и запоминает его SHA256-отпечаток.
5. **Проверка A** до отключения паролей: новый SSH-вход под администратором + одноразовый код. Скрипт сверяет журнал sshd с отпечатком ключа.
6. Применяет SSH-политику, UFW и консервативные sysctl. Перед изменением сети запускаются таймер отката на 30 минут и boot-guard.
7. **Проверка B** после применения ограничений. Пока она не пройдена, сетевые изменения можно откатить.
8. Включает fail2ban для sshd с блокировкой через UFW и автоматические обновления безопасности без автоперезагрузки.

Если ключ не установлен, журнал входа недоступен или проверка не пройдена, парольный SSH не отключается.

## Что скрипт не делает

- Не создаёт второго пользователя с UID 0.
- Не отключает локальную консоль провайдера — она остаётся аварийным каналом.
- Не удаляет существующих пользователей, но не добавляет их в SSH-`AllowUsers`.
- Не закрывает уже открытые SSH-сеансы. После проверки B перезагрузите сервер в согласованное окно.
- Не меняет порт SSH: нестандартный порт уменьшает шум сканеров, но не является границей безопасности.
- Не открывает дополнительные порты: UFW пропускает только SSH.
- Не включает 2FA, CrowdSec, auditd, фильтрацию исходящего трафика и автоперезагрузку.
- Не отключает IPv6 и IP forwarding и не применяет сетевые sysctl внутри контейнеров.
- Не перезагружает сервер автоматически.
- Не принимает приватный ключ: ввод ключа скрыт, а приватный ключ останавливает установку.

По умолчанию отключены TCP-, agent- и X11-forwarding в SSH; SFTP продолжает работать. Если туннели нужны, это меняют вручную в управляемом drop-in.

Fail2ban блокирует адрес через UFW на всех портах, а не только на SSH; бан действует 1 час и может задеть пользователей за общим NAT. Loopback и IP, с которого прошла проверка B, добавляются в `ignoreip`. При смене IP администратора whitelist нужно обновить.

## Требования

- Debian 13.x, Ubuntu 24.04 LTS или Ubuntu 26.04 LTS.
- Свежий сервер без собственной политики UFW и без `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups`/`Match` в sshd.
- Если основной `sshd_config` не подключает `sshd_config.d`, в drop-in-файлах не должно быть `Port`, `ListenAddress`, `AddressFamily` или `AuthorizedKeysFile`: иначе после проверки A изменились бы порты или путь к ключам. Установщик такой случай отклоняет.
- Root или пользователь с sudo и интерактивный TTY.
- Для однострочного запуска: `curl` или `wget` и `tar` на сервере; локально для варианта с паролем — `sshpass`.
- Публичный ключ на вашем компьютере, например `~/.ssh/id_ed25519.pub`.
- Второй независимый SSH-сеанс для проверок A и B.
- Работающая консоль или средства восстановления провайдера; желателен снимок VPS.

UFW и sshd с нестандартными ограничениями намеренно не перезаписываются: установщик остановится и покажет причину. Docker не запрещён, но опубликованные им порты могут обходить UFW; скрипт запросит отдельное подтверждение.

## Быстрый старт

Установщик можно запустить одной строкой: не нужно вручную клонировать репозиторий и переключать ветку. `bootstrap.sh` скачает ветку `from-ai`, распакует её во временный каталог и запустит `setup.sh` в интерактивном TTY. После завершения `setup.sh` сам запустит acceptance-проверку.

### На сервере от root

Одна строка:

```bash
curl -fsSL https://raw.githubusercontent.com/Felix0417/new-server-configuration/from-ai/bootstrap.sh | bash
```

```bash
# Пояснения:
#   bootstrap.sh — загрузчик ветки from-ai; после merge замените from-ai на master
#   curl или wget — нужны на сервере для загрузки; wget -qO- URL | bash тоже работает
#   запуск от root — bootstrap проверит права и наличие интерактивного TTY
```

### С локальной машины по паролю root

Одна строка:

```bash
read -rsp 'Root password: ' SSHPASS; export SSHPASS; SERVER=203.0.113.10; sshpass -e ssh -tt -p 22 -o PreferredAuthentications=password -o PubkeyAuthentication=no -o KbdInteractiveAuthentication=no -o StrictHostKeyChecking=accept-new root@"$SERVER" 'curl -fsSL https://raw.githubusercontent.com/Felix0417/new-server-configuration/from-ai/bootstrap.sh | bash'; unset SSHPASS
```

```bash
# Параметры локального запуска:
#   SERVER=203.0.113.10 — адрес сервера
#   -p 22 — SSH-порт
#   SSHPASS — root-пароль; вводится скрыто и не попадает в history
#   sshpass — нужен локально: sudo apt install sshpass
#   bootstrap.sh — загрузчик ветки from-ai; после merge замените from-ai на master
#   StrictHostKeyChecking=accept-new — принять новый host key без вопроса
#   -tt — выделить TTY на сервере (обязательно для интерактивных проверок входа)
```

Скрипт сам спросит имя администратора, пароль и попросит вставить публичный ключ. Если ключа ещё нет:

```bash
ssh-keygen -t ed25519 -a 100 -C "admin@server" -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub
```

Это быстрый старт через загрузчик. Если нужен предварительный аудит, скачайте ветку и запустите `setup.sh` вручную; доступны флаги:

| Флаг | Назначение |
|---|---|
| `--dry-run` | показать план и проверки без изменений |
| `--resume` | продолжить прерванный запуск с новыми проверками входа |
| `--help` | справка |

Флагов для пропуска проверок, возврата парольного SSH или принудительного запуска нет.

## SSH-политика

Политика хранится в `/etc/ssh/sshd_config.d/00-server-setup.conf`. Этот файл подключается первым, поэтому его значения перекрывают cloud-init и остальные drop-in.

| Параметр | Значение |
|---|---|
| `PasswordAuthentication` | `no` |
| `KbdInteractiveAuthentication` | `no` |
| `PubkeyAuthentication` | `yes` |
| `AuthenticationMethods` | `publickey` |
| `PermitRootLogin` | `no` |
| `PermitEmptyPasswords` | `no` |
| `AllowUsers` | только созданный администратор |
| `MaxAuthTries` | `3` |
| `MaxSessions` | `3` |
| `LoginGraceTime` | `15m` |
| `UseDNS` | `no` |
| `PermitUserEnvironment` | `no` |
| `X11Forwarding`, `AllowAgentForwarding`, `AllowTcpForwarding`, `PermitTunnel` | `no` |
| `LogLevel` | `VERBOSE` |

`MaxAuthTries`, `MaxSessions` и `LoginGraceTime` записываются в drop-in уже без комментариев — вручную править основной `sshd_config` не нужно.

> `LoginGraceTime 15m` задан по текущим требованиям. Это больше стандартных 2 минут и даёт больше времени на незавершённое подключение; если такой запас не нужен, значение можно уменьшить в drop-in.

Порт SSH не меняется. Установщик определяет все фактические порты sshd, включая `ListenAddress` и systemd socket activation, и открывает их в UFW.

## Две проверки входа

Обе проверки требуют **нового** SSH-подключения. Уже открытый сеанс, даже под новым администратором, не подходит.

1. Установщик создаёт одноразовый файл, принадлежащий новому администратору, и печатает путь к нему. Значение файла в вывод не попадает.
2. Вы открываете отдельный терминал и подключаетесь:

   ```bash
   ssh -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
       -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
       -o ControlMaster=no -o ControlPath=none \
       -i ~/.ssh/id_ed25519 -p 22 admin@SERVER
   ```

   Подставьте свой ключ, адрес и имя администратора. Если sshd использует несколько портов, установщик покажет их все; откройте тот, через который реально входите.
3. В новом сеансе выполните `cat <путь>` и введите код в установщик.
4. Скрипт ищет в journald или `/var/log/auth.log` новую запись `Accepted publickey for <user>` после начала проверки и сверяет отпечаток установленного ключа. Нужно совпадение и кода, и записи журнала с этим ключом.

Проверка A проходит до отключения паролей, проверка B — после применения всех сетевых ограничений. При обрыве SSH-сеанса не закрывайте установщик: после повторного подключения можно выполнить `sudo ./setup.sh --resume`. Таймер и boot-guard продолжают работать.

Не используйте SSH-мультиплексирование при проверке: при `ControlMaster` новый сеанс может переиспользовать старое соединение и не создать запись `Accepted publickey`. Скрипт запоминает SHA256-отпечаток ключа и требует именно его. Если в `authorized_keys` есть другие ключи, незавершённая установка останавливается.

## После установки

Проверку конфигурации не нужно запускать вручную: через 2 секунды после завершения установщик сам запускает `tests/acceptance/verify.sh`, печатает его вывод и добавляет результат в итоговый отчёт. Если проверка нашла замечания, `setup.sh` завершается с ненулевым кодом.

Повторная проверка после исправлений или изменений — одной строкой:

```bash
sudo tests/acceptance/verify.sh
```

Автопроверка проверяет конфигурацию sshd, UFW, fail2ban, автообновления, права ключа, sysctl и удаление boot-guard. Проверки, которые требуют входа с другого адреса или перезагрузки (отказ парольного/root-входа, вход после reboot), остаются внешними и описаны в [docs/TESTING.md](docs/TESTING.md).

Сначала убедитесь, что вход по ключу работает, и только потом перезагружайте сервер: перезагрузка нужна после обновлений ядра. Автоперезагрузка намеренно выключена. Повторный запуск `sudo ./setup.sh` на уже завершённом сервере также запускает автоматическую проверку.

## Если что-то пошло не так

Перед изменением сети установщик сохраняет SSH, UFW, cloud-init и sysctl в `/var/backups/server-setup/` и запускает таймер на 30 минут. При ошибке настройки откатываются сразу. При обрыве SSH-сеанса таймер продолжает работать, а `--resume` позволяет вернуться к проверке входа.

На время неподтверждённой транзакции включается boot-guard: если сервер перезагрузится до проверки B, через 30 секунд после загрузки тот же helper запустит откат. После успешной проверки B таймер и boot-guard снимаются. Автоматического отката после подтверждения нет — резервные копии остаются для ручного восстановления.

Если доступ потерян, используйте консоль провайдера. Диагностика и команды восстановления — в [docs/RECOVERY.md](docs/RECOVERY.md). Не удаляйте резервные копии до проверки входа после перезагрузки.

## Файлы и резервные копии

| Путь | Назначение |
|---|---|
| `/etc/ssh/sshd_config.d/00-server-setup.conf` | управляемая политика SSH |
| `/etc/cloud/cloud.cfg.d/99-server-setup-ssh.cfg` | защита от возврата парольного SSH через cloud-init |
| `/etc/ufw/` | правила UFW |
| `/etc/fail2ban/jail.d/zz-server-setup-sshd.local` | jail sshd и `banaction=ufw` |
| `/etc/sysctl.d/99-zz-server-setup.conf` | консервативные параметры ядра и сети |
| `/etc/apt/apt.conf.d/99-server-setup-*` | периодические обновления и запрет автоперезагрузки |
| `/var/backups/server-setup/network.*` | резервная копия сетевых настроек до транзакции |
| `/var/lib/server-setup/` | состояние, helper и метаданные транзакции |
| `/etc/systemd/system/server-setup-rollback-boot.*` | временный boot-guard на период неподтверждённой транзакции |
| `/var/log/server-setup/install.log` | журнал установки |
| `/var/log/server-setup/rollback.log` | журнал отката |

Скрипт не пишет пароли, приватные ключи и одноразовые коды в свои файлы и логи. Пароль администратора хранится системой как хеш в `/etc/shadow`, одноразовый код существует только в `/run` на время проверки.

## Устанавливаемые компоненты

| Компонент | Зачем нужен | Документация |
|---|---|---|
| OpenSSH Server | ключевой вход, запрет паролей и root, ограничение пользователей | [Ubuntu: OpenSSH server](https://ubuntu.com/server/docs/how-to/security/openssh-server), [sshd_config(5)](https://man.openbsd.org/sshd_config) |
| UFW | входящая политика deny, открыт только SSH | [Ubuntu: Firewall](https://ubuntu.com/server/docs/how-to/security/firewalls) |
| fail2ban и python3-systemd | ограничение перебора SSH и блокировка через UFW | [fail2ban-client(1)](https://manpages.debian.org/trixie/fail2ban/fail2ban-client.1.en.html), [действие ufw](https://github.com/fail2ban/fail2ban/blob/master/config/action.d/ufw.conf) |
| unattended-upgrades | автоматические обновления безопасности без автоперезагрузки | [Ubuntu: Automatic updates](https://ubuntu.com/server/docs/how-to/software/automatic-updates) |
| needrestart | сообщает о сервисах, которым нужен перезапуск | [пакет needrestart](https://packages.debian.org/trixie/needrestart) |
| iproute2 (`ss`) | определяет фактические SSH-порты, включая socket activation | [ss(8)](https://man7.org/linux/man-pages/man8/ss.8.html) |
| sudo | root-полномочия администратора | [sudoers(5)](https://manpages.debian.org/trixie/sudo/sudoers.5.en.html) |
| cloud-init | не даёт вернуть парольный SSH после перезагрузки, если он установлен | [cloud-init documentation](https://cloudinit.readthedocs.io/en/latest/) |

Скрипт использует штатные пакеты Debian/Ubuntu и не добавляет сторонние репозитории. При нестандартном `50unattended-upgrades` установщик выдаёт предупреждение.

## Тестирование

```bash
bash tests/run.sh
```

CI дополнительно запускает ShellCheck и `shfmt -d`. Это статические проверки и юнит-тесты; реальные входы, firewall, таймер и перезагрузка проверяются на одноразовом сервере по [docs/TESTING.md](docs/TESTING.md).

**Live-проверка 30–31.12.2026, Ubuntu 26.04 LTS.**

- Установка, проверки A/B, UFW, fail2ban, sudo, sysctl и acceptance-аудитор (20/20) прошли.
- Проверки A/B выполнялись с временным ключом, сгенерированным на сервере; после теста временный ключ удалён, установлен ключ владельца. Владелец подтвердил вход финальным ключом.
- Root и парольный SSH снаружи отклоняются; UFW открывает только 22/tcp; fail2ban заблокировал реальные сканеры.
- После live-проверки исправлен ложный WARN о неостановленном таймере: транзиентный `.service` создаётся лениво, поэтому останавливать нужно сам `.timer`.
- Автопроверка после установки, bootstrap и новые SSH-лимиты добавлены после live-прогона; для них нужны статические проверки и повторный live-прогон.
- Не проверялись: перезагрузка и срабатывание boot-guard/отката.

## Что можно добавить

- **2FA для SSH**: публичный ключ + TOTP, с резервными кодами. См. [Ubuntu: TOTP/HOTP](https://ubuntu.com/server/docs/how-to/security/two-factor-authentication-with-totp-or-hotp).
- **CrowdSec** как альтернатива fail2ban. Не включайте два блокировщика без понимания приоритета правил. См. [CrowdSec documentation](https://docs.crowdsec.net/).
- **auditd и централизованные журналы** для расследования инцидентов. См. [auditd(8)](https://man7.org/linux/man-pages/man8/auditd.8.html).
- **Ограничение исходящего трафика**: уменьшает последствия компрометации, но легко ломает обновления и приложения.
- **Ограничение SSH по доверенным сетям** в UFW или firewall провайдера. Не подходит при динамическом IP без VPN.
- **Firewall облачного провайдера** как второй слой.
- **Регулярные снимки и проверка восстановления.**
- **Плановая перезагрузка** после обновлений ядра. Автоперезагрузка выключена намеренно.

Смена порта SSH не считается мерой защиты: она лишь уменьшает шум. Основные меры — ключевой вход, закрытая поверхность атаки, отдельный администратор, UFW, fail2ban и обновления.

## Источники

Ссылки проверены 30.12.2026.

Официальные материалы:

- [Debian 13 release information](https://debian.org/releases/trixie)
- [Ubuntu 26.04 LTS released](https://ubuntu.com/blog/canonical-releases-ubuntu-26-04-lts-resolute-raccoon)
- [OpenSSH sshd_config(5)](https://man.openbsd.org/sshd_config)
- [Ubuntu Server: OpenSSH server](https://ubuntu.com/server/docs/how-to/security/openssh-server)
- [Ubuntu Server: Firewall](https://ubuntu.com/server/docs/how-to/security/firewalls)
- [Ubuntu Server: Automatic updates](https://ubuntu.com/server/docs/how-to/software/automatic-updates)
- [Ubuntu Server: Two-factor authentication](https://ubuntu.com/server/docs/how-to/security/two-factor-authentication-with-totp-or-hotp)
- [Debian Security Information](https://www.debian.org/security/)
- [fail2ban-client(1), Debian 13](https://manpages.debian.org/trixie/fail2ban/fail2ban-client.1.en.html)
- [fail2ban: action.d/ufw.conf](https://github.com/fail2ban/fail2ban/blob/master/config/action.d/ufw.conf)
- [cloud-init documentation](https://cloudinit.readthedocs.io/en/latest/)

Материалы, с которых начиналась работа:

- [Как защитить сервер Linux. Подробный гайд](https://struchkov.dev/blog/ru/linux-basic-security/)
- [Памятка по безопасности VPS/VDS на Ubuntu и Debian](https://kiberlis.ru/pamyatka-po-bezopasnosti-vps-vds-servera-ubuntu-debian/)
- [Безопасность VPS: защита SSH, 2FA, Fail2Ban](https://vpsexpert.ru/bezopasnost/)
- [Как защитить свой VDS-сервер: 53 000 попыток взлома за 5 дней](https://habr.com/ru/companies/lansoft_career/articles/956730/)
