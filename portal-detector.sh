#!/bin/bash
# portal-detector.sh — captive portal（网页认证网络）探测器
#
# 用法：bash portal-detector.sh
# 由 launchd 用户代理在 /Library/Preferences/SystemConfiguration 变化后、
# 以及每 60 秒各触发一次。
#
# 纪律：探测器永不打扰人——任何一步失败都静默 exit 0，只写日志；
# 只有「确认是 portal」且「没有重复打开」时才用默认浏览器打开认证页。

set -u

# launchd 用户代理的环境里可能没有 HOME，用 ~ 展开兜底（HOME 在时优先用 HOME）
HOME_DIR="${HOME:-$(cd ~ 2>/dev/null && pwd)}"
export HOME="$HOME_DIR"
STATE_DIR="${HOME_DIR}/.local/state/portal-detector"
LOG_FILE="${STATE_DIR}/detector.log"
LAST_OPEN="${STATE_DIR}/last-open.json"
LAST_OPEN_ANY="${STATE_DIR}/last-open-any"

LOG_MAX_BYTES=204800        # 日志超过 200KB 截断保留后半
PER_GATEWAY_WINDOW=600      # 同一网关 10 分钟内不重复打开
GLOBAL_WINDOW=60            # 全局 60 秒防抖
MAX_RUN_LOG_LINES=3         # 每次运行最多写 3 行日志
TOTAL_BUDGET=11             # 全程总时限（秒，从脚本启动起算），留 1 秒余量到 12 秒
PROBE_HOST="captive.apple.com"
PROBE_PATH="/hotspot-detect.html"

RUN_LOG_LINES=0
SCRIPT_START=$(date +%s)
DEADLINE=$(( SCRIPT_START + TOTAL_BUDGET ))

mkdir -p "$STATE_DIR" 2>/dev/null || exit 0

rotate_log() {
  [ -f "$LOG_FILE" ] || return 0
  local size
  size=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)
  case "$size" in ''|*[!0-9]*) size=0 ;; esac
  if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
    tail -c $((size / 2)) "$LOG_FILE" > "${LOG_FILE}.tmp.$$" 2>/dev/null \
      && mv "${LOG_FILE}.tmp.$$" "$LOG_FILE" 2>/dev/null
  fi
}

log() {
  [ "$RUN_LOG_LINES" -ge "$MAX_RUN_LOG_LINES" ] && return 0
  RUN_LOG_LINES=$((RUN_LOG_LINES + 1))
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null
}

is_ipv4() {
  printf '%s' "${1:-}" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
}

# 读 last-open.json 里本网关上次打开的 epoch；没有则输出空
read_last_gateway() {
  [ -f "$LAST_OPEN" ] || return 0
  tr -d '{}' < "$LAST_OPEN" 2>/dev/null \
    | tr ',' '\n' \
    | sed 's/"//g' 2>/dev/null \
    | awk -F':' -v gw="$gateway" '
        {
          k = $1; v = $2
          gsub(/[[:space:]]/, "", k)
          gsub(/[[:space:]]/, "", v)
          if (k == gw && v != "") { print v; exit }
        }'
}

# 写 last-open.json：保留其它网关的条目，更新本网关的 epoch
write_last_gateway() {
  local others tmp
  others=""
  if [ -f "$LAST_OPEN" ]; then
    others=$(tr -d '{}' < "$LAST_OPEN" 2>/dev/null \
      | tr ',' '\n' \
      | sed 's/"//g' 2>/dev/null \
      | awk -F':' -v gw="$gateway" '
          {
            k = $1; v = $2
            gsub(/[[:space:]]/, "", k)
            gsub(/[[:space:]]/, "", v)
            if (k == "" || v == "" || k == gw) next
            printf "%s\"%s\": %s", (n++ ? ", " : ""), k, v
          }')
  fi
  tmp="${LAST_OPEN}.tmp.$$"
  if [ -n "$others" ]; then
    printf '{%s, "%s": %s}\n' "$others" "$gateway" "$now" > "$tmp" 2>/dev/null
  else
    printf '{"%s": %s}\n' "$gateway" "$now" > "$tmp" 2>/dev/null
  fi
  mv "$tmp" "$LAST_OPEN" 2>/dev/null
}

rotate_log

# 1. 主接口与网关
route_info=$(route -n get default 2>/dev/null)
gateway=$(printf '%s\n' "$route_info" | awk '/^[[:space:]]*gateway:/{print $2; exit}')
iface=$(printf '%s\n' "$route_info" | awk '/^[[:space:]]*interface:/{print $2; exit}')

if [ -z "$gateway" ] || ! is_ipv4 "$gateway"; then
  log "没有可用的默认网关 route_gateway=${gateway:-none}"
  exit 0
fi
if [ -z "$iface" ]; then
  log "没有默认接口 gateway=$gateway"
  exit 0
fi

# 2. 该接口 DHCP 下发的 DNS
dhcp_info=$(ipconfig getpacket "$iface" 2>/dev/null)
dhcp_dns=$(printf '%s\n' "$dhcp_info" | grep '^domain_name_server' | head -1 \
  | sed -e 's/.*{//' -e 's/}.*//' -e 's/,.*//' 2>/dev/null \
  | tr -d '[:space:]')

if ! is_ipv4 "$dhcp_dns"; then
  log "dhcp_dns 缺失 iface=$iface gateway=$gateway"
  exit 0
fi

# 3. 用该 DNS 解析探测域名（取前 3 个 IPv4）
probe_ips=$(dig +short +time=2 +tries=1 @"$dhcp_dns" "$PROBE_HOST" A 2>/dev/null \
  | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -3)

if [ -z "$probe_ips" ]; then
  log "dns 解析失败 dns=$dhcp_dns host=$PROBE_HOST iface=$iface"
  exit 0
fi

# 4. 绑定物理网卡取探测页（--interface 走接口作用域路由，绕开 TUN 代理）
body=""
probe_ip=""
while IFS= read -r ip; do
  [ -z "$ip" ] && continue
  remaining=$(( DEADLINE - $(date +%s) ))
  [ "$remaining" -le 0 ] && break
  m=4
  [ "$remaining" -lt 4 ] && m=$remaining
  body=$(curl -s -m "$m" --resolve "${PROBE_HOST}:80:${ip}" --interface "$iface" \
    "http://${PROBE_HOST}${PROBE_PATH}" 2>/dev/null)
  if [ -n "$body" ]; then
    probe_ip="$ip"
    break
  fi
done <<< "$probe_ips"

# 5. 判定：全部超时/空 → 纯阻断型 portal，诚实下界，不处理
if [ -z "$body" ]; then
  log "探测超时或空响应 iface=$iface gateway=$gateway"
  exit 0
fi

case "$body" in
  *Success*)
    log "probe ok (Success) iface=$iface gateway=$gateway"
    exit 0
    ;;
esac

# 6. portal 确认，提取认证页地址（通用，不写死店名）
URL_PATTERN='http://[0-9.][^"'"'"' ]*'
candidates=$(printf '%s' "$body" | grep -o "$URL_PATTERN" 2>/dev/null | head -20)
url=""
if [ -n "$candidates" ]; then
  url=$(printf '%s\n' "$candidates" | grep -F 'url=' | head -1)
  if [ -z "$url" ]; then
    url=$(printf '%s\n' "$candidates" | head -1)
  fi
fi

if [ -z "$url" ] && [ -n "$probe_ip" ]; then
  remaining=$(( DEADLINE - $(date +%s) ))
  m=3
  [ "$remaining" -lt 3 ] && m=$remaining
  if [ "$m" -gt 0 ]; then
    location=$(curl -s -I -m "$m" --resolve "${PROBE_HOST}:80:${probe_ip}" --interface "$iface" \
      "http://${PROBE_HOST}${PROBE_PATH}" 2>/dev/null \
      | grep -i '^location:' | head -1 \
      | sed -e 's/^[Ll]ocation:[[:space:]]*//' 2>/dev/null \
      | tr -d '\r')
    case "$location" in
      http://*|https://*) url="$location" ;;
    esac
  fi
fi

if [ -z "$url" ]; then
  url="http://${gateway}"
fi

# 7. 去重与防抖
# a. 系统已经弹出原生认证窗口 → 不重复
if pgrep -f "Captive Network Assistant" >/dev/null 2>&1; then
  log "portal 确认但原生窗口已在 (native window open) gateway=$gateway iface=$iface"
  exit 0
fi

now=$(date +%s)

# b. 同一网关 10 分钟内开过 → 不重复
last_gateway=$(read_last_gateway)
case "$last_gateway" in ''|*[!0-9]*) last_gateway=0 ;; esac
if [ "$last_gateway" -gt 0 ] && [ $((now - last_gateway)) -lt "$PER_GATEWAY_WINDOW" ]; then
  exit 0
fi

# c. 全局 60 秒防抖
last_any=0
if [ -f "$LAST_OPEN_ANY" ]; then
  last_any=$(head -1 "$LAST_OPEN_ANY" 2>/dev/null)
fi
case "$last_any" in ''|*[!0-9]*) last_any=0 ;; esac
if [ "$last_any" -gt 0 ] && [ $((now - last_any)) -lt "$GLOBAL_WINDOW" ]; then
  exit 0
fi

# 8. 打开认证页并记账
open "$url" >/dev/null 2>&1
write_last_gateway
printf '%s\n' "$now" > "$LAST_OPEN_ANY" 2>/dev/null

log "opened portal url=$url gateway=$gateway iface=$iface"

exit 0
