# HYTR performance diagnostics and bounded UDP socket tuning.
# Raise runtime floors only. Do not reduce existing larger values or rewrite
# the host's sysctl configuration. New sockets use the updated limits.
hytr_udp_buffers() {
  local name target value applied max
  for name in net.core.rmem_max net.core.wmem_max net.core.rmem_default; do
    target=16777216
    if [[ $name == net.core.rmem_default ]]; then
      target=1048576
      max=$(sysctl -n net.core.rmem_max 2>/dev/null) || max=
      if [[ ! $max =~ ^[0-9]{1,10}$ ]] || (( 10#$max < target )); then
        warn "$name: не увеличен, недостаточный rmem_max"; continue
      fi
    fi
    if ! value=$(sysctl -n "$name" 2>/dev/null) || [[ ! $value =~ ^[0-9]{1,10}$ ]]; then
      warn "$name: невозможно прочитать текущее значение"; continue
    fi
    if (( 10#$value >= target )); then
      note "$name: $value (сохранено)"; continue
    fi
    if sysctl -w "$name=$target" >/dev/null 2>&1 && applied=$(sysctl -n "$name" 2>/dev/null) && [[ $applied =~ ^[0-9]{1,10}$ ]] && (( 10#$applied >= target )); then
      ok "$name: $value → $applied"
    else
      warn "$name: не удалось подтвердить увеличение $value → $target; запуск транспорта продолжается"
    fi
  done
  return 0
}

hytr_perf() {
  local name value
  section "Сеть и производительность" "Роль: $(role); режим: $(cf LINK_MODE direct-tt)"
  for name in net.core.rmem_max net.core.wmem_max net.core.rmem_default net.core.wmem_default net.ipv4.tcp_congestion_control net.core.default_qdisc; do
    value=$(sysctl -n "$name" 2>/dev/null) || value=недоступно
    kv "$name" "$value"
    if [[ $name == net.core.*mem_max && $value =~ ^[0-9]+$ ]] && (( value < 16777216 )); then
      note "Лимит ниже 16 МиБ (ориентир документации Hysteria2); проверьте журнал транспорта."
    fi
  done
  section "UDP: накопленные счётчики ядра"
  if [[ -r /proc/net/snmp ]]; then
    awk '$1=="Udp:" {if(!seen++){for(i=2;i<=NF;i++) k[i]=$i} else {for(i=2;i<=NF;i++) if(k[i] ~ /^(InDatagrams|OutDatagrams|InErrors|RcvbufErrors|SndbufErrors|NoPorts)$/) printf "  %s: %s\n", k[i], $i}}' /proc/net/snmp
  fi
  note "Снимите показания до и после теста; важен прирост ошибок, а не абсолютное число."
  if command -v ip >/dev/null; then
    section "Интерфейсы и MTU"
    ip -br link
    if hytr_is_link; then ip -s link show wg-hytr || true; fi
  fi
  if command -v ss >/dev/null; then
    section "Фактические UDP-буферы и потери сокетов HYTR"
    ss -ulnpm | awk '/users:.*"(sing-box|hytr-hysteria)"/ {print; found=1; next} found {if ($0 ~ /skmem:/) print; found=0}' || true
  fi
  note "hytr speedtest — загрузка через туннель и напрямую (без участка клиент → VPS-1)."
  note "Настройки системы не изменены."
}

hytr_speed_sample() {
  local label=$1 url=$2 data rc=0 bytes rate code ttfb total extra
  shift 2
  data=$(LC_ALL=C curl -q -4 -fsS --proto "=https" --connect-timeout 10 --max-time 60 "$@" -o /dev/null -w "%{size_download} %{speed_download} %{http_code} %{time_starttransfer} %{time_total}" "$url") || rc=$?
  read -r bytes rate code ttfb total extra <<<"$data"
  if [[ ${bytes:-} =~ ^[0-9]+([.][0-9]+)?$ && ${rate:-} =~ ^[0-9]+([.][0-9]+)?$ && ${code:-} =~ ^[0-9]{3}$ && ${ttfb:-} =~ ^[0-9]+([.][0-9]+)?$ && ${total:-} =~ ^[0-9]+([.][0-9]+)?$ && -z ${extra:-} ]]; then
    LC_ALL=C awk -v label="$label" -v n="$bytes" -v r="$rate" -v http="$code" -v t="$ttfb" -v all="$total" 'BEGIN{printf "%s: %.2f Мбит/с; %.0f байт; HTTP %s; TTFB %.3f с; всего %.3f с\n",label,r*8/1000000,n,http,t,all}'
  else
    warn "$label: нет корректного результата измерения."
    return 1
  fi
  if (( rc != 0 )) || [[ $code != 200 ]] || ! LC_ALL=C awk -v n="$bytes" 'BEGIN{exit (n==25000000?0:1)}'; then
    warn "$label: неполный или неуспешный тест (curl: $rc). Не сравнивайте как завершённое измерение."
    return 1
  fi
}

hy_speedtest() {
  local url=https://speed.cloudflare.com/__down?bytes=25000000 rc=0
  section "Тест загрузки" "25 МБ на измерение; IPv4; одинаковый URL; до 60 секунд на запрос."
  if [[ $(role) == gateway ]]; then
    hytr_speed_sample "Через зарубежный выход" "$url" --noproxy "" -x "socks5h://127.0.0.1:$TEST_PORT" || rc=1
  fi
  hytr_speed_sample "Прямой выход этого VPS" "$url" --noproxy "*" || rc=1
  note "Это HTTP-загрузка с VPS, не тест всей цепочки от телефона. Anycast/CDN может выбрать разные площадки."
  return "$rc"
}
