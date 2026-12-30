# Защита нового сервера Debian/Ubuntu

Интерактивный Bash-инсталлятор `setup.sh` для первичной настройки свежего VPS с Debian 13 или Ubuntu 24.04/26.04 LTS. Он обновляет систему, создаёт отдельного администратора, закрывает SSH для паролей и root, настраивает UFW, sysctl, fail2ban и автоматические обновления безопасности.

Главное отличие от набора команд «вставить и забыть»: **парольный SSH отключается только после того, как оператор докажет новый вход по ключу**, а сетевые изменения защищены независимым таймером отката на 30 минут.

> **Статус проверки.** Автоматические проверки и форматирование проходят. Полная приёмка с реальным SSH-входом, UFW и перезагрузкой должна быть выполнена на одноразовом VPS: см. [docs/TESTING.md](docs/TESTING.md). До её завершения не используйте скрипт как единственную защиту рабочего сервера.
>
> **Live-проверка 2026-12-30 (Ubuntu 26.04 LTS).** Установка, проверки A/B, UFW, fail2ban, sudo, sysctl и acceptance-аудитор прошли. Проверки A/B выполнялись через временный ключ, так как приватный ключ оператора не передавался; после теста временный ключ заменён публичным ключом оператора. Перезагрузка, boot-guard и вход финальным ключом не проверялись, поэтому PR остаётся draft.

## Что делает скрипт

1. Проверяет ОС, systemd, права, место, текущий SSH, UFW, Docker, учётные записи и активные сервисы.
2. Обновляет систему и устанавливает пакеты из штатных репозиториев.
3. Создаёт нового администратора, задаёт ему пароль и выдаёт root-полномочия через `sudo`.
4. Проверяет и устанавливает публичный SSH-ключ.
5. **Проверка входа A.** До отключения паролей оператор открывает новый SSH-сеанс под новым администратором, читает одноразовый код и вводит его. Скрипт независимо сверяет журнал sshd.
6. Применяет политику SSH, UFW и консервативные sysctl. Перед этим запускается сторожевой таймер отката.
7. **Проверка входа B.** После включения ограничений нужен ещё один новый вход. Только после него таймер снимается.
8. Включает fail2ban для sshd с блокировкой через UFW и автоматические обновления безопасности без автоперезагрузки.

Если публичного ключа нет, журнал входа недоступен или оператор не может подтвердить новый вход, парольный SSH не отключается.

## Что скрипт не делает

- Не создаёт второго пользователя с UID 0. `root`-доступ предоставляется через `sudo` с паролем.
- Не отключает root и локальную консоль. Консоль провайдера остаётся аварийным каналом.
- Не удаляет существующих пользователей и не блокирует их локальные учётные записи, но не включает их в SSH-`AllowUsers`.
- Не завершает уже открытые SSH-сеансы и не убивает процессы других пользователей. После проверки B перезагрузите сервер в согласованное окно, чтобы закрыть старые сессии; новые входы уже ограничены.
- Не меняет порт SSH: смена порта уменьшает шум сканеров, но не является границей безопасности.
- Отключает TCP-, agent- и X11-forwarding в SSH. SFTP продолжает работать. Если туннели или проброс агента нужны, это меняют вручную в управляемом drop-in и перезагружают sshd.
- Fail2ban блокирует адрес через UFW на всех портах, а не только SSH; бан действует 1 час и может задеть пользователей за общим NAT. Loopback и IP, с которого прошла проверка входа B, добавляются в `ignoreip`. Это сознательный компромисс ради единого firewall-слоя; при смене IP администратора whitelist нужно обновить.
- Не отключает IPv6 и IP forwarding, не применяет сетевые sysctl внутри контейнеров.
- Не открывает дополнительные порты. Всё, кроме SSH, закрывается входящей политикой UFW.
- Не включает 2FA, CrowdSec, auditd, фильтрацию исходящего трафика и автоперезагрузку.
- Не перезагружает сервер автоматически.
- Не принимает и не генерирует приватный ключ. Ввод ключа скрыт; если вставлен приватный ключ, установка останавливается и требует ротации.

## Требования

- Debian 13.x, Ubuntu 24.04 LTS или Ubuntu 26.04 LTS.
- Свежий сервер без собственной политики UFW и без `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups`/`Match` в sshd.
- Если основной `sshd_config` не подключает `sshd_config.d`, в drop-in-файлах не должно быть `Port`, `ListenAddress`, `AddressFamily` или `AuthorizedKeysFile`: их активация изменила бы порты/путь к ключам после проверки A. Установщик такой случай отклоняет.
- Root или пользователь с `sudo`, интерактивный TTY.
- Публичный ключ на вашем компьютере, например `~/.ssh/id_ed25519.pub`.
- Второй независимый SSH-сеанс для проверок A и B.
- Работающая консоль/средства восстановления провайдера; желателен снимок VPS.

UFW и sshd с нестандартными ограничениями намеренно не перезаписываются: установщик остановится и покажет причину. Docker не запрещён, но опубликованные им порты могут обходить UFW; скрипт запросит отдельное подтверждение.

## Быстрый старт

На своём компьютере:

```bash
ssh-keygen -t ed25519 -a 100 -C "admin@server" -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub
```

На сервере:

```bash
git clone https://github.com/Felix0417/new-server-configuration.git
cd new-server-configuration
git switch from-ai   # пока изменения не влиты в master
sudo ./setup.sh --dry-run
sudo ./setup.sh
```

Не запускайте скрипт через `curl | bash`: его код должен быть проверен из репозитория. Вставляйте в установщик только **публичный** ключ. Во время работы не закрывайте текущий SSH-сеанс.

### Параметры

| Команда | Назначение |
|---|---|
| `sudo ./setup.sh` | интерактивная настройка |
| `sudo ./setup.sh --dry-run` | показать план и проверки без изменений |
| `sudo ./setup.sh --resume` | продолжить прерванный запуск с обязательными новыми проверками входа |
| `sudo ./setup.sh --help` | справка |

Флагов для пропуска проверок входа, возврата парольного SSH или принудительного запуска нет.

## Как проходит проверка входа

Обе проверки требуют **нового** SSH-подключения. Уже открытый сеанс, даже под новым администратором, не подходит.

1. Установщик создаёт одноразовый файл, принадлежащий новому администратору, и печатает путь к нему. Значение файла в вывод установщика не попадает.
2. Вы открываете отдельный терминал и подключаетесь с параметрами:

   ```bash
   ssh -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
       -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
       -o ControlMaster=no -o ControlPath=none \
       -i ~/.ssh/id_ed25519 -p 22 admin@SERVER
   ```

   Подставьте свой путь к ключу, адрес и имя администратора. Если sshd или systemd-сокет использует нестандартные порты, установщик покажет все фактические порты и откроет их в UFW; в примере используется один из них.
3. В новом сеансе выполните `cat <путь>` и введите код в установщик.
4. Скрипт ищет в journald или `/var/log/auth.log` новую запись `Accepted publickey for <user>` после начала проверки и сверяет отпечаток установленного ключа. Только совпадение кода и записи журнала с нужным ключом открывает следующий этап.

Проверка A проходит до отключения паролей. Проверка B — после применения всех сетевых ограничений. Если B не подтверждена, сторожевой таймер вернёт прежние настройки. Установщик запоминает SHA256-отпечаток установленного ключа и требует именно его в журнале. Если записанный ключ отсутствует в `authorized_keys` или файл содержит другие ключи, запуск останавливается. Во время незавершённой установки в `authorized_keys` должен быть ровно один ключ — записанный установщиком.

Для входа не используется SSH-мультиплексирование: при `ControlMaster` новый сеанс может переиспользовать старое соединение и не создать запись `Accepted publickey`. Не закрывайте установщик и исходный сеанс до сообщения об успешном завершении.

## Ручная проверка после запуска

```bash
sudo tests/acceptance/verify.sh

sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|authenticationmethods|allowusers|port) '
sudo ufw status verbose
sudo fail2ban-client status sshd
sudo systemctl --failed
sudo journalctl -u ssh -n 50 --no-pager
```

Ожидается:

- `passwordauthentication no`, `kbdinteractiveauthentication no`;
- `permitrootlogin no`;
- `authenticationmethods publickey`;
- `allowusers` содержит только созданного администратора;
- UFW активен, входящие запрещены по умолчанию, открыты только фактические SSH-порты;
- fail2ban активен, jail `sshd` загружен;
- вход по ключу под администратором работает, парольный и root-вход отклоняются.

Негативные проверки:

```bash
# Ожидается отказ: Permission denied (publickey)
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    -o KbdInteractiveAuthentication=no admin@SERVER

# Root-вход должен быть запрещён
ssh -o PreferredAuthentications=publickey -i ~/.ssh/id_ed25519 root@SERVER
```

После обновления ядра или библиотек перезагрузите сервер и повторите вход и проверки. Автоперезагрузка намеренно выключена. Подробный сценарий с ожидаемыми результатами — в [docs/TESTING.md](docs/TESTING.md).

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
| `/var/lib/server-setup/` | состояние, резервный helper и метаданные транзакции |
| `/etc/systemd/system/server-setup-rollback-boot.*` | временный boot-guard на период неподтверждённой транзакции |
| `/var/log/server-setup/install.log` | журнал установки |
| `/var/log/server-setup/rollback.log` | журнал отката |

Скрипт не пишет пароли, приватные ключи и значения одноразовых кодов в свои файлы и логи. Пароль администратора штатно хранится системой как хеш в `/etc/shadow`; одноразовый код существует только в `/run` на время проверки.

## Блокировка и восстановление

Перед изменением сети установщик запускает systemd-таймер на 30 минут и сохраняет SSH, UFW, cloud-init и sysctl. При ошибке или отказе оператора настройки возвращаются сразу. При обрыве SSH-сеанса (SIGHUP) изменения не откатываются немедленно: таймер продолжает работать, а после повторного подключения можно выполнить `sudo ./setup.sh --resume`. На время неподтверждённой транзакции также включается boot-guard: если сервер перезагрузится до проверки B, через 30 секунд после загрузки он автоматически запустит тот же откат. После успешной проверки B оба механизма снимаются.

После успешной проверки B таймер снимается. Автоматического отката после этого нет: резервные копии остаются для ручного восстановления. Если доступ потерян, используйте консоль провайдера и [docs/RECOVERY.md](docs/RECOVERY.md). Не удаляйте резервные копии до подтверждения входа после перезагрузки.

## Установленные программы и источники

| Компонент | Зачем нужен | Документация |
|---|---|---|
| OpenSSH Server | ключевой вход, запрет паролей и root, ограничение пользователей | [Ubuntu: OpenSSH server](https://ubuntu.com/server/docs/how-to/security/openssh-server), [sshd_config(5)](https://man.openbsd.org/sshd_config) |
| UFW | входящая политика по умолчанию deny, открыт только SSH | [Ubuntu: Firewall](https://ubuntu.com/server/docs/how-to/security/firewalls) |
| fail2ban + python3-systemd | ограничение перебора SSH, journald-backend и блокировка через UFW | [fail2ban-client(1), Debian 13](https://manpages.debian.org/trixie/fail2ban/fail2ban-client.1.en.html), [действие ufw](https://github.com/fail2ban/fail2ban/blob/master/config/action.d/ufw.conf) |
| unattended-upgrades | автоматические обновления безопасности без автоперезагрузки | [Ubuntu: Automatic updates](https://ubuntu.com/server/docs/how-to/software/automatic-updates) |
| needrestart | сообщает о сервисах, которым нужен перезапуск после обновления | [пакет needrestart, Debian](https://packages.debian.org/trixie/needrestart) |
| iproute2 (`ss`) | определяет фактические SSH-порт(ы), включая `ListenAddress` и socket activation | [ss(8)](https://man7.org/linux/man-pages/man8/ss.8.html) |
| sudo | root-полномочия для нового администратора | [sudoers(5), Debian](https://manpages.debian.org/trixie/sudo/sudoers.5.en.html) |
| cloud-init | не даёт вернуть парольный SSH после перезагрузки | [cloud-init documentation](https://cloudinit.readthedocs.io/en/latest/) |

Скрипт использует штатные пакеты Debian/Ubuntu и не добавляет сторонние репозитории. Настройка автоматических обновлений опирается на штатные origins дистрибутива; при нестандартном `50unattended-upgrades` установщик выдаёт предупреждение.

## Дополнительные меры, которые стоит рассмотреть

Они не включены по умолчанию, потому что увеличивают сложность и риск блокировки:

- **2FA для SSH**: публичный ключ как первый фактор и TOTP как второй. Требует резервных кодов и отдельной проверки PAM. См. [руководство Ubuntu TOTP/HOTP](https://ubuntu.com/server/docs/how-to/security/two-factor-authentication-with-totp-or-hotp).
- **CrowdSec** как альтернатива fail2ban с общими сценариями обнаружения. Не включайте два блокировщика без понимания приоритета правил. См. [CrowdSec documentation](https://docs.crowdsec.net/).
- **auditd и централизованный сбор журналов**: помогают расследовать инциденты, но требуют хранения и ретенции. См. [auditd(8)](https://man7.org/linux/man-pages/man8/auditd.8.html).
- **Ограничение исходящего трафика**: уменьшает последствия компрометации, но легко ломает обновления и работу приложений.
- **Ограничение SSH по доверенным сетям** на уровне UFW или firewall провайдера. Не подходит при динамическом IP без VPN.
- **Firewall облачного провайдера** как второй слой до host-firewall.
- **Регулярные снимки и проверка восстановления**. Firewall не заменяет резервные копии.
- **Плановая перезагрузка** после обновлений ядра в согласованное окно. Автоперезагрузка выключена намеренно.

Смена порта SSH не считается мерой защиты: она лишь уменьшает шум. Основные меры здесь — ключевой вход, закрытая поверхность атаки, отдельный администратор, UFW, fail2ban и обновления.

## Проверка и статус

```bash
bash tests/run.sh
```

CI дополнительно запускает ShellCheck и `shfmt -d`. Это статические проверки и юнит-тесты. Реальные входы, firewall, systemd-таймер и перезагрузка проверяются на одноразовой VM/VPS по [docs/TESTING.md](docs/TESTING.md). Текущий статус приёмки — в начале этого файла.

## Источники

Ссылки проверены 30.12.2026.

Официальные материалы:

- [Debian 13 release information](https://debian.org/releases/trixie) — актуальный стабильный выпуск и дата обновления на момент проверки.
- [Ubuntu 26.04 LTS released](https://ubuntu.com/blog/canonical-releases-ubuntu-26-04-lts-resolute-raccoon) — дата релиза и характеристики LTS.
- [OpenSSH sshd_config(5)](https://man.openbsd.org/sshd_config) — семантика `Include`, `AuthenticationMethods`, `AllowUsers` и других параметров.
- [Ubuntu Server: OpenSSH server](https://ubuntu.com/server/docs/how-to/security/openssh-server)
- [Ubuntu Server: Firewall](https://ubuntu.com/server/docs/how-to/security/firewalls)
- [Ubuntu Server: Automatic updates](https://ubuntu.com/server/docs/how-to/software/automatic-updates)
- [Ubuntu Server: Two-factor authentication](https://ubuntu.com/server/docs/how-to/security/two-factor-authentication-with-totp-or-hotp)
- [Debian Security Information](https://www.debian.org/security/) — актуальные сведения о безопасности Debian.
- [fail2ban-client(1), Debian 13](https://manpages.debian.org/trixie/fail2ban/fail2ban-client.1.en.html)
- [fail2ban: action.d/ufw.conf](https://github.com/fail2ban/fail2ban/blob/master/config/action.d/ufw.conf)
- [cloud-init documentation](https://cloudinit.readthedocs.io/en/latest/)

Материалы, с которых начиналась работа:

- [Как защитить сервер Linux. Подробный гайд](https://struchkov.dev/blog/ru/linux-basic-security/)
- [Памятка по безопасности VPS/VDS на Ubuntu и Debian](https://kiberlis.ru/pamyatka-po-bezopasnosti-vps-vds-servera-ubuntu-debian/)
- [Безопасность VPS: защита SSH, 2FA, Fail2Ban](https://vpsexpert.ru/bezopasnost/)
- [Как защитить свой VDS-сервер: 53 000 попыток взлома за 5 дней](https://habr.com/ru/companies/lansoft_career/articles/956730/)
