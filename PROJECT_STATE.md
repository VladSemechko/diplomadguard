# PROJECT_STATE.md — Состояние проекта и архитектура

## 1. Утверждённые решения
| Параметр | Принятое решение |
|---|---|
| Язык | 100% Bash (`bash` + `curl` + `jq` + `awk` + `tput` + `openssl`) |
| ОС целевых серверов | Ubuntu 22.04 / 24.04 LTS (`x86_64` / `aarch64`), минимум 1 vCPU / 2 ГБ ОЗУ |
| Оркестрация | Docker Engine + Docker Compose (`adguard/adguardhome:latest` + `nginx:alpine`, `network_mode: host`) |
| Изоляция веб-панели | AdGuard API/Web строго на `127.0.0.1:8080`; Nginx отдаёт `/dns-query` всегда, `/` закрыт (`403`) по умолчанию и переключается из `agh-panel` (`nginx -s reload`, без перезапуска DNS) + опция ограничения по IP + таймер автозакрытия (`systemd-run`) |
| Режимы сети и SSL | 1) Сервер с доменом и SSL (VPS/офис): Let's Encrypt (`--webroot`, без остановки DNS) или готовые `.crt`/`.key` (например, Минцифры/корп. УЦ); 2) Локальный LAN без домена: самоподписанный SSL на локальный IP для шифрования веб-панели. Плюс опция установки корневых сертификатов НУЦ Минцифры в Ubuntu |
| Отказоустойчивость | Два DNS-адреса на роутере (Primary IP + Secondary IP). Связь узлов по выделенному SSH-ключу `ed25519`: автосинхронизация API каждые 10 мин (`systemd timer`), ручной синк, удалённый мониторинг CPU/RAM/диска + DNS-метрик и управление Secondary из `agh-panel` на Primary |
| Hardening ОС и DNS | UFW + контроль порта 53 на VPS (закрыть / только IP офиса / открыть), смена порта SSH, SSH-ключи, Fail2ban, `unattended-upgrades`, `DNSSEC`, `RateLimit=20`, Safe Browsing |
| Апстримы по умолчанию | Шифрованный Яндекс DNS (`https://common.dot.dns.yandex.net/dns-query`, `tls://common.dot.dns.yandex.net`), опционально: Яндекс Безопасный, Quad9 Security, Cloudflare, AdGuard DNS |
| Блок-листы по умолчанию | AdGuard DNS (`filter_1`), AdGuard Russian (`filter_1_Russian`), URLHaus Malware (`filter_11`), Phishing URL Blocklist (`filter_30`), HaGeZi Threat Intelligence (`filter_44`), автообновление раз в 24ч |
| Резервное копирование | Ежедневный `systemd timer`, ротация 14 копий в `/var/backups/adguard-stack/`, бэкап и восстановление из `agh-panel` |

## 2. Карта модулей
- `install.sh` — единая точка входа (поддержка локального запуска и `curl | sudo bash`), интерактивный мастер для Primary и Secondary, пошаговая верификация.
- `uninstall.sh` — аккуратное удаление стека, таймеров и Nginx/Docker-контейнеров.
- `lib/common.sh` — логирование, валидаторы (IP, CIDR, домен, email, порт), работа с `stack.env` / `credentials.env`, хелперы подтверждения и повтора шагов.
- `lib/hardening.sh` — пакеты, освобождение порта 53 (`systemd-resolved`), SSH hardening, UFW, Fail2ban, `unattended-upgrades`.
- `lib/docker_stack.sh` — установка Docker + Compose plugin, генерация `docker-compose.yml` и конфигов Nginx (`default.conf`, `web_access.inc`).
- `lib/ssl.sh` — Let's Encrypt (`--webroot` + deploy-hook), импорт своих сертификатов с проверкой соответствия ключа, генерация self-signed для LAN, установка корневых сертификатов НУЦ Минцифры.
- `lib/adguard_api.sh` — единый клиент REST API AdGuard Home (поддержка контекста `local` и `secondary` по SSH ED25519).
- `lib/adguard_init.sh` — настройка нового контейнера через wizard API (`/control/install/configure`), установка апстримов, TLS (DoT/DoQ + `allow_unencrypted_doh`), блок-листов, DNSSEC, RateLimit и Safe Browsing.
- `lib/sync.sh` — синхронизация конфигурации Primary -> Secondary через REST API (фильтры, правила, сервисы, перезаписи, DNS-настройки, клиенты, доступ) + настройка `adguard-stack-sync.timer`.
- `lib/backup.sh` — создание/ротация/восстановление резервных копий + `adguard-stack-backup.timer`.
- `panel/agh-panel.sh` — главная консольная панель управления (`/usr/local/bin/agh-panel`).
- `panel/ui.sh` — ANSI-отрисовка, прогресс-бары, sparkline-графики (`▁▂▃▄▅▆▇█`), форматирование таблиц.
- `panel/dashboard.sh` — живой мониторинг (CPU/RAM/диск/контейнеры/UFW/Fail2ban + статистика, графики и топы AdGuard Home).
- `panel/querylog.sh` — журнал запросов, поиск, проверка домена, очистка.
- `panel/settings.sh` — полное управление настройками AdGuard Home (защита, фильтры, правила, сервисы, DNS, безопасность, перезаписи, клиенты, контроль доступа).
- `panel/web_toggle.sh` — открытие/закрытие веб-панели через Nginx + ограничение по IP + автозакрытие по таймеру (`systemd-run`).
- `panel/nodes.sh` — привязка Secondary по SSH ED25519, переключение активного узла в панели, сводный статус кластера и ручной запуск синхронизации.
- `tests/lint_and_unit.sh` — автоматическая проверка синтаксиса `bash -n`, LF-окончаний строк и модульных тестов.

## 3. Текущий статус
- [x] Архитектура и план согласованы (`implementation_plan.md`)
- [x] Файлы контекста и документация (`AGENTS.md`, `PROJECT_STATE.md`, `README.md`)
- [x] Базовые модули (`install.sh`, `uninstall.sh`, `lib/common.sh`, `lib/hardening.sh`, `lib/docker_stack.sh`, `lib/ssl.sh`)
- [x] API, инициализация, синк и бэкапы (`lib/adguard_api.sh`, `lib/adguard_init.sh`, `lib/sync.sh`, `lib/backup.sh`)
- [x] Консольная панель (`panel/*.sh`)
- [x] Автотесты (`tests/lint_and_unit.sh` — 59/59 PASS: LF, `bash -n`, валидаторы, генераторы Nginx/Compose, UI, DoH YAML patch, UFW port 53 parser) и финальный аудит краевых случаев
- [x] Первичный прогон `[0/7]`–`[7/7]` на живом VPS Ubuntu 22.04 (DoH/DoT/DoQ, блок-листы, `403` на `/`, управление портом 53, обновление с GitHub)
- [ ] Ручное тестирование на 1–2 ВМ Ubuntu 22.04/24.04 (стенд пользователя для 4-й главы ВКР, включая Secondary-узел и синк)
- [ ] На потом (опционально): секретная URL-ссылка входа в веб-панель через `HttpOnly; Secure` cookie в Nginx (`lib/docker_stack.sh` + `panel/web_toggle.sh`), чтобы по обычному `/` всегда был `403`/`404` даже при открытой панели
- [ ] На потом (косметика): выровнять ширину заголовков колонок в таблице журнала запросов (`panel/querylog.sh`) и финальная визуальная полировка рамки в `install.sh`
