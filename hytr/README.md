# HYTR — Hysteria2 & TrustTunnel Gateway

HYTR — сетевой шлюз для двух собственных или администрируемых владельцем VPS. Разделяет пользовательский доступ, маршрутизацию, прикладное проксирование и защищённую межсерверную связность.

## Архитектура

- VPS-1: входящий Hysteria2 (sing-box), DNS и правила прямого/удалённого выхода.
- VPS-2: TrustTunnel Server, выход в Интернет.
- Direct TrustTunnel: без межсерверного Hysteria2 и WireGuard.
- Reverse/Direct interserver link: отдельный транспорт Hysteria2, приватная сеть WireGuard 10.77.0.0/30, TrustTunnel HTTP/2 или HTTP/3. Публичный TrustTunnel в link-режимах закрыт по умолчанию.
- Обфускация пользовательского и межсерверного Hysteria2 выбирается отдельно.

```text
Клиент → Hysteria2 → sing-box (VPS-1) → Direct → Интернет
                        |
                        +→ TrustTunnelClient → WireGuard
                             ↕ Hysteria2 (межсерверный)
                           WireGuard → TrustTunnel (VPS-2) → Интернет
```

## Требования

Два выделенных VPS на Debian/Ubuntu или Rocky Linux с systemd; root, независимая консоль восстановления, x86_64 или aarch64. Действующие доменные имена и TLS-сертификаты (Teleport ACME, готовые PEM или ACME). Не допускаются конфликтующие установки TT/HYT/RP и sing-box; установленный Teleport допускается. CI не заменяет проверку конкретного дистрибутива и сети хостера.

Типовые порты: UDP 4433 — пользовательский вход, UDP 4444 — межсерверный транспорт, TCP/UDP 8443 — TrustTunnel. В link-режиме TrustTunnel приватный. TCP/80 для HTTP-01 ACME, не нужен при внешнем сертификате. Не занимайте TCP/443, если его использует Teleport.

## Установка

После публикации релиза v0.2.3 в независимом репозитории на каждом VPS:

```bash
curl -4fLO https://github.com/fLex0id/hytr/releases/download/v0.2.3/hytr.sh
curl -4fLO https://github.com/fLex0id/hytr/releases/download/v0.2.3/hytr.sh.sha256
sha256sum -c hytr.sh.sha256 && bash hytr.sh install
```

| Режим | Первый VPS | Второй VPS | Завершение |
|---|---|---|---|
| 1 — Direct TrustTunnel | VPS-2, пункт 1, сервер | VPS-1, пункт 1, шлюз; ключ TrustTunnel | Проверить клиент |
| 2 — Reverse link | VPS-1, пункт 2; код сопряжения | VPS-2, пункт 4; код, затем TrustTunnel и ключ | Вернуться на VPS-1: `hytr install`, ввести ключ TrustTunnel |
| 3 — Direct link | VPS-2, пункт 3, код и TrustTunnel | VPS-1, пункт 4, код и ключ TrustTunnel | Проверить клиент |

Пункт 4 — только для второго VPS в link-режимах. Код H2-... и ключ TrustTunnel — разные секреты. Не публикуйте их и необработанные журналы. Смена режима на действующем сервере не является автоматической миграцией.

## Управление

```bash
hytr
hytr status
hytr doctor
hytr transport status
hytr logs
hytr logs install
hytr cert status
hytr perf
hytr speedtest
```

VPS-1: `hytr list`, `hytr show ИМЯ`. VPS-2: `hytr users`, `hytr key ИМЯ`. Код сопряжения на слушателе: `hytr transport code`.

`hytr update` использует стабильные релизы независимого репозитория и проверяет SHA256 и синтаксис. При переходе со старого репозитория скачайте новый проверенный установщик вручную. Не используйте деинсталлятор как обычный способ обновления.

## Производительность

`hytr perf` читает MTU, системные лимиты буферов и накопленные UDP-счётчики; ничего не изменяет.
`hytr speedtest` проверяет 25 МБ HTTP-загрузки напрямую с VPS и, на шлюзе, через удалённый выход. Это не тест всей цепочки от телефона. Anycast/CDN может выбрать разные площадки.

Снимите `hytr perf` до и после теста на обоих VPS. При росте RcvbufErrors/SndbufErrors проверяйте UDP-буферы. Официальная документация Hysteria2 рекомендует пределы 16 МиБ: https://hysteria.network/docs/advanced/Performance/. В link-режимах HYTR перед каждым запуском межсерверного Hysteria2 увеличивает текущие лимиты `net.core.rmem_max` и `net.core.wmem_max` минимум до 16 МиБ, а `net.core.rmem_default` — минимум до 1 МиБ для UDP-сокетов пересылки. Более высокие значения сохраняются; `wmem_default`, CUBIC/BBR, qdisc и MTU не меняются. Это глобальные параметры ядра на время текущей загрузки, без записи в `/etc/sysctl.d`; они применяются повторно при запуске службы. При отказе ядра настройка предупреждает в журнале, но не блокирует старт транспорта. Для отключения автонастройки задайте `HYTR_UDP_TUNE="0"` в `/etc/tt/tt.conf` (не уменьшает уже поднятые лимиты). На существующей link-установке после установки обновления выполните `hytr transport repair`, затем `systemctl restart hytr-transport` на каждом VPS по отдельности, чтобы новые сокеты получили лимиты. Деинсталлятор не уменьшает текущие глобальные значения; после перезагрузки без HYTR действуют обычные настройки ОС. MTU WireGuard 1280 и протоколы сохранены. Измеряйте потери, задержки и пропускную способность по отдельным участкам.

## Удаление

```bash
curl -4fLO https://github.com/fLex0id/hytr/releases/download/v0.2.3/hytr-uninstall.sh
curl -4fLO https://github.com/fLex0id/hytr/releases/download/v0.2.3/hytr-uninstall.sh.sha256
sha256sum -c hytr-uninstall.sh.sha256
bash hytr-uninstall.sh --check
bash hytr-uninstall.sh
```

Удаляйте только на VPS, принадлежащих HYTR, через независимую консоль. Деинсталлятор проверяет владельца конфигурации и роль, требует подтверждения, сохраняет закрытый архив, останавливает службы и удаляет принадлежащие HYTR правила. Пакеты, общие пользователи, swap, внешние ACME-хранилища и порты 80/443 не удаляются. Nginx, если был настроен проектом, возвращается к сохранённой конфигурации и остаётся остановленным. Проверьте его самостоятельно, если использовали отдельно. Архив содержит секреты, не публикуйте его. При конфликте владельца или отсутствии подтверждающих файлов удаление останавливается.

## Сборка и тестирование

```bash
python3 hytr/build.py
bash -n dist/hytr.sh
python3 -m unittest discover -s hytr -p test_link.py -v
bash hytr/check_regressions.sh
bash hytr/check_install_ui.sh
bash hytr/check_performance.sh
```

Каталоги hyt и src — общие исходники, необходимые для генерации standalone-установщика. CI использует проверенные неизменённые бинарники TrustTunnelClient, выполняет тесты прямого режима, приватного канала, сертификатов, UI и удаления в одноразовом окружении. Не считайте CI измерением реального внешнего сетевого маршрута.

Лицензия: MIT. Сторонние компоненты распространяются на условиях их собственных лицензий.
