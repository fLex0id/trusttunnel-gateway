# shellcheck shell=bash
# Teleport owns and renews its ACME certificate. HYT only reads a cache snapshot.
hy_tp_default() { printf '/var/lib/teleport/acme/%s\n' "$1"; }
hy_tp_stage() (
  set -e
  umask 077
  local host=$1 source=$2 base="$ETC/hyt-certs" stage
  [[ $source == /* && -f $source && ! -L $source && $(stat -c %u "$source") == 0 ]] || { err "Не найден защищённый файл ACME Teleport"; exit 1; }
  install -d -m 700 "$base" || exit 1
  stage=$(mktemp -d "$base/gen-XXXXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  # Read once: the cache may be atomically replaced by Teleport during renewal.
  python3 -I - "$source" "$stage/cache" <<'PY' || exit 1
import os,stat,sys
fd=os.open(sys.argv[1],os.O_RDONLY|os.O_NOFOLLOW)
with os.fdopen(fd,"rb") as f:
    s=os.fstat(f.fileno())
    if not stat.S_ISREG(s.st_mode) or s.st_uid!=0 or s.st_mode&0o077:
        raise SystemExit("ACME cache must be root-owned and private")
    data=f.read(1048577)
    if not data or len(data)>1048576: raise SystemExit("Invalid ACME cache size")
with open(sys.argv[2],"xb") as f: f.write(data)
PY
  awk '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/' "$stage/cache" >"$stage/fullchain.pem" || exit 1
  openssl pkey -in "$stage/cache" -passin pass: -out "$stage/privkey.pem" 2>/dev/null || exit 1
  rm -f "$stage/cache" || exit 1
  chmod 600 "$stage/fullchain.pem" "$stage/privkey.pem" || exit 1
  hy_cert_check "$host" "$stage/fullchain.pem" "$stage/privkey.pem" >&2 || exit 1
  trap - EXIT
  printf '%s\n' "$stage"
)
hy_tp_sync() {
  local host source stage oldcert oldkey
  host=$(cf HY_HOST); source=$(cf HY_TP_SOURCE "$(hy_tp_default "$host")")
  if ! stage=$(hy_tp_stage "$host" "$source"); then
    warn "Сертификат Teleport не прочитан или не прошёл проверку; действующая конфигурация сохранена"
    return 1
  fi
  oldcert=$(cf HY_CERT); oldkey=$(cf HY_KEY)
  if files_equal "$stage/fullchain.pem" "$oldcert" && files_equal "$stage/privkey.pem" "$oldkey"; then
    rm -rf -- "$stage"
    if hy_cert_config_matches "$oldcert" "$oldkey"; then ok "Сертификат Teleport не изменился"; return 0; fi
    HY_TUNNEL_OPTIONAL=1; gw_apply; return
  fi
  # Generation paths are switched through the existing rollback-aware settings transaction.
  HY_TUNNEL_OPTIONAL=1
  if gw_set HY_CERT "$stage/fullchain.pem" HY_KEY "$stage/privkey.pem"; then
    ok "Новый сертификат Teleport применён в Hysteria2"; return 0
  fi
  warn "Синхронизация не применена; предыдущие настройки возвращены либо требуется проверка журнала"
  return 1
}
hy_cert_select() {
  # Returns cert/key/cmode/tp_source through Bash dynamic scope.
  local h=$1 default=$(cf HY_CERT_MODE certbot) source stage chosen=${HY_CERT_MODE:-}
  cert=${HY_CERT:-}; key=${HY_KEY:-}; tp_source=
  if [[ -n $cert || -n $key ]]; then
    [[ -n $cert && -n $key ]] || { err "Нужны оба HY_CERT и HY_KEY"; return 1; }
    chosen=external
  fi
  source=${HY_TP_SOURCE:-$(cf HY_TP_SOURCE "$(hy_tp_default "$h")")}
  if [[ -z $(cf HY_CERT_MODE) && -f $source ]]; then default=teleport; fi
  if [[ -n $chosen && $chosen != teleport && $chosen != external && $chosen != certbot ]]; then err "HY_CERT_MODE: teleport, external или certbot"; return 1; fi
  choose chosen "Источник TLS-сертификата" "$default" \
    "teleport|Teleport ACME|использовать сертификат Teleport и автоматически обновлять копию" \
    "external|Готовые PEM-файлы|внешнее продление" \
    "certbot|Let's Encrypt (Certbot)|новый выпуск через TCP/80 только при необходимости"
  cmode=$chosen
  case $cmode in
    teleport)
      tp_source=$source
      if [[ ! -f $tp_source && -t 0 ]]; then tp_source=; ask tp_source "Файл ACME-кэша Teleport" "$source" '^/[^[:cntrl:]]+$' "Абсолютный путь"; fi
      stage=$(hy_tp_stage "$h" "$tp_source") || { err "Не удалось получить сертификат Teleport; проверьте домен и путь"; return 1; }
      cert=$stage/fullchain.pem; key=$stage/privkey.pem ;;
    external)
      if [[ -z $cert ]]; then ask cert "Файл полной цепочки сертификатов" "$(cf HY_CERT)" '^/[^[:cntrl:]]+$' "Абсолютный путь"; fi
      if [[ -z $key ]]; then ask key "Файл приватного ключа" "$(cf HY_KEY)" '^/[^[:cntrl:]]+$' "Абсолютный путь"; fi ;;
    certbot)
      cert=/etc/letsencrypt/live/$h/fullchain.pem
      key=/etc/letsencrypt/live/$h/privkey.pem
      if ! hy_cert_check "$h" "$cert" "$key" 2>/dev/null; then
        [[ -z $(ss -H -ltn 'sport = :80') ]] || { err "TCP/80 занят — выберите Teleport или готовые PEM-файлы"; return 1; }
        certbot_install || { err "Не удалось установить Certbot"; return 1; }
        fw_open 80/tcp || return 1
        # Do not retry issuance automatically; Certbot prints the actual ACME error and retry-after.
        if ! "$(certbot_bin)" certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email --cert-name "$h" -d "$h"; then
          err "Certbot завершился ошибкой ACME (см. сообщение выше и /var/log/letsencrypt/letsencrypt.log). Можно выбрать другой источник сертификата."
          return 1
        fi
      fi ;;
    *) return 1 ;;
  esac
  [[ $cert == /* && $key == /* ]] && hy_cert_check "$h" "$cert" "$key" || { err "TLS: проверьте цепочку, домен, срок и соответствие ключа"; return 1; }
}
# Both roles have different persisted certificate-source keys.
hy_cert_source() {
  local mode
  case $(role) in
    gateway) mode=$(cf HY_CERT_MODE external) ;;
    server) mode=$(cf CERT_CLIENT) ;;
    *) mode= ;;
  esac
  case $mode in
    external|teleport|certbot) printf '%s\n' "$mode" ;;
    acme) printf '%s\n' 'acme.sh' ;;
    self) printf '%s\n' 'self (тестовый)' ;;
    *) printf '%s\n' 'не указан' ;;
  esac
}
hy_cert_cmd() {
  local action=${1:-status} cert key cmode tp_source
  if [[ $(role) == server ]]; then
    case $action in
      status) kv "Источник" "$(hy_cert_source)"; openssl x509 -in "$(cert_dir)/fullchain.pem" -noout -subject -issuer -dates ;;
      renew) if [[ $(cf CERT_CLIENT) == self ]]; then note "Тестовый самоподписанный сертификат не продлевается"; return 0; fi; cert_renew_check ;;
      *) note "На зарубежном сервере источник выбирается при установке (hyt install server)"; return 1 ;;
    esac
    return
  fi
  need_role gateway
  case $action in
    status) kv "Источник" "$(hy_cert_source)"
      [[ $(cf HY_CERT_MODE) != teleport ]] || kv "ACME-кэш" "$(cf HY_TP_SOURCE)"
      openssl x509 -in "$(cf HY_CERT)" -noout -subject -issuer -dates || return 1
      systemctl list-timers hyt-cert.timer --no-pager ;;
    select) systemctl is-active --quiet sing-box || { err "Шлюз не запущен — продолжите hyt install gateway"; return 1; }
      hy_cert_select "$(cf HY_HOST)" || return 1
      gw_set HY_CERT_MODE "$cmode" HY_CERT "$cert" HY_KEY "$key" HY_TP_SOURCE "$tp_source" &&
        systemctl enable --now hyt-cert.timer ;;
    renew) systemctl is-active --quiet sing-box || { err "Шлюз остановлен"; return 1; }; gw_renew ;;
    *) err "cert status|select|renew"; return 1 ;;
  esac
}

hy_cert_config_matches() {
  python3 -I - "$HY_CONFIG" "$1" "$2" <<'PY'
import json,sys
try:
    with open(sys.argv[1]) as f: cfg=json.load(f)
    tls=next(x["tls"] for x in cfg["inbounds"] if x.get("tag")=="hy2-in")
    with open(sys.argv[2]) as c,open(sys.argv[3]) as k:
        sys.exit(0 if tls["certificate"]==c.read().splitlines() and tls["key"]==k.read().splitlines() else 1)
except (OSError,ValueError,KeyError,StopIteration,TypeError):
    sys.exit(1)
PY
}
