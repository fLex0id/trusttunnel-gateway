# tt-hy2.sh — Hysteria2 Salamander

Экспериментальный дополнительный вход для установленного TrustTunnel Gateway v3.1.x.
На VPS-1 отдельный процесс sing-box с Hysteria2/UDP и Salamander, без замены WireGuard
или OpenVPN и без изменения VPS-2. Политика DNS, исходящие маршруты и SRS читаются
из применённого конфига оригинального шлюза. Автоматическая синхронизация каждые 30 с;
при изменениях процесс перезапускается, при ошибке мод останавливается.

Требуется sing-box 1.14.6+, действительный TLS-сертификат для публичного FQDN.
Если есть сертификат Let's Encrypt в стандартном каталоге, используется он;
иначе certbot получает сертификат через standalone HTTP-01 (TCP/80 должен быть
свободен и доступен извне). Можно указать существующие сертификат и ключ
последними двумя аргументами install. Не отключается проверка сертификатов.
Для продления через certbot необходимо сохранять доступность ACME challenge.
Если сертификат управляется отдельно, мод читает его по исходному пути.

На VPS-1 от root (замените gateway.example.com на свой домен):

```bash
curl -fLO https://github.com/fLex0id/trusttunnel-gateway/releases/download/hy2-v1.0.0/tt-hy2.sh
curl -fLO https://github.com/fLex0id/trusttunnel-gateway/releases/download/hy2-v1.0.0/tt-hy2.sh.sha256
sha256sum -c tt-hy2.sh.sha256 && bash tt-hy2.sh install gateway.example.com 443 iphone
```

Разрешите UDP-порт в панели VPS. TCP/443 не нужен этому входу.
Скопируйте выведенный URI в клиент с поддержкой Hysteria2 Salamander, например
Shadowrocket. URI содержит секреты; не публикуйте его. В клиенте настройте
маршрутизацию всего нужного трафика и DNS через прокси, отключите IPv6-обход
и прямой fallback. Hysteria2 является прокси, а не WireGuard-совместимым
L3-туннелем: клиентские маршруты и DNS-запросы зависят от приложения.
Salamander не совместим с обычным HTTP/3; проходимость в конкретной сети не гарантируется.

```bash
tt-hy2 status
tt-hy2 show iphone
tt-hy2 add laptop
tt-hy2 list
tt-hy2 revoke laptop
tt-hy2 disable
tt-hy2 enable
tt-hy2 resume
tt-hy2 update
```

Мод обновляется отдельно, с проверкой SHA256, версии, синтаксиса и откатом
при неудачном старте. Основные компоненты и списки обновляются через
tt update и tt ru update. При остановке мода его настройки сохраняются.
При обновлении списка или сертификата активные Hysteria2-сессии могут
переподключиться. Синхронизация не атомарна с основным шлюзом: окно до 30 с.

Для SOCKS5 UDP ASSOCIATE клиент TrustTunnel выделяет динамический UDP-порт на localhost. Разрешение на такие сокеты действует только для маркированного исходящего SOCKS5-соединения sing-box; прямой outbound этого разрешения не имеет.
