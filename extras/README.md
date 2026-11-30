# tt-ovpn.sh — экспериментальный TCP-вход для TrustTunnel Gateway

Дополнение к уже установленному шлюзу tt.sh v3.1.x. Зарубежный сервер, WireGuard,
маршрутизация sing-box, split DNS и SRS не переустанавливаются. OpenVPN Community
2.6+ устанавливается через системный пакетный менеджер. OpenVPN TCP не является
маскировкой HTTPS и не гарантирует проходимость в фильтруемых сетях.

На внутреннем VPS от root:

```bash
curl -fLO https://github.com/fLex0id/trusttunnel-gateway/releases/download/ovpn-v1.0.0/tt-ovpn.sh
curl -fLO https://github.com/fLex0id/trusttunnel-gateway/releases/download/ovpn-v1.0.0/tt-ovpn.sh.sha256
sha256sum -c tt-ovpn.sh.sha256 && bash tt-ovpn.sh install ruv.whoopsnet.com 8443 iphone
```

Порт TCP 8443 при необходимости разрешите в панели хостера. Импортируйте
/etc/openvpn/tt-ovpn/profiles/iphone.ovpn в OpenVPN Connect. Профиль содержит закрытый
ключ; передавайте его только по защищённому каналу. На iOS включите Block IPv6
и Seamless Tunnel. Не подключайте одновременно оба VPN на устройстве.

```bash
tt-ovpn status
tt-ovpn add laptop
tt-ovpn show laptop
tt-ovpn revoke laptop
tt-ovpn disable
tt-ovpn enable
tt-ovpn update
```

Сертификаты клиентские на 365 дней; при истечении создайте профиль с новым именем.
Отзыв отключает клиента через ccd-exclusive и перезапускает OpenVPN.
Мод хранит отдельный PKI в /etc/openvpn/tt-ovpn, не удаляет его при остановке.
Не используйте мод на VPS, где требуется обычный IPv4 forwarding. Подсеть
10.11.43.0/24, интерфейс ttovpn0, mark 0x5454 и таблица 10443 зарезервированы
для мода. Отдельные nftables-правила блокируют транзит и IPv6 через туннель.
Таймер актуализирует TPROXY-порт после изменения основной конфигурации.
Если установка не завершилась, PKI не перезаписывается автоматически.

Обновление мода загружает версию из отдельного канала, SHA256 и синтаксис
проверяются до замены, при неуспешном запуске восстанавливается предыдущий
скрипт. Основные компоненты и списки обновляются обычными командами tt update
и tt ru update. Пакеты OpenVPN обновляются через apt/dnf.

Если конфигурация и PKI уже созданы, но установка службы оборвалась, повторите
`bash tt-ovpn.sh resume` (или `tt-ovpn resume`, если команда установлена).
