#!/bin/sh
# 单 IP 下载额度限速 v2.5（Debian + Alpine 通用，纯 nftables，不碰 tc）
#
# 原理：自动识别默认网卡和本机主 IP，只统计该网卡回程给客户端 IP 的流量
#       （ct direction reply，即代理下载方向），单个 IP 累计达到额度 -> 限速
#       -> 到时自动解除、计数清零、重新累计。限速期间流量不计入下一轮。
#
# 用法：
#   sh ip-quota-throttle.sh                 # 交互菜单（自己设置额度/限速/时间）
#   sh ip-quota-throttle.sh install         # 按当前/默认参数安装（10GB / 5Mbps / 1小时）
#   QUOTA_GB=20 LIMIT_MBPS=10 BAN_HOURS=2 sh ip-quota-throttle.sh install
#   sh ip-quota-throttle.sh status          # 查看状态
#   sh ip-quota-throttle.sh clear-throttle  # 一键清除限流：解除所有被限速IP，保留累计计数
#   sh ip-quota-throttle.sh clear-limit     # 一键清除限速：所有IP限速+计数全清，重新累计
#   sh ip-quota-throttle.sh clear-timer     # 一键清除时间：只解除被限IP并清其计数，其他IP计数保留
#   sh ip-quota-throttle.sh unthrottle <IP> [IP...]   # 解除指定IP限速并清零其计数（--keep 保留计数）
#   sh ip-quota-throttle.sh unthrottle-all  # 解除所有IP限速，保留累计计数
#   sh ip-quota-throttle.sh clear-usage <IP> [IP...]  # 清除指定IP用量计数（不限速状态）
#   sh ip-quota-throttle.sh uninstall       # 完全卸载
#   菜单 6/7 可按编号选择 IP 解除限速 / 清除用量（多选如 1,3，all=全部）
#
# 注意：只适用于直连节点（Reality / SS 直连等）。CF 隧道节点不能用。
#       用量计数 24 小时无流量自动清零（usage 集合 timeout 24h，有流量会刷新）；
#       慢慢下、24 小时内累计不到额度的 IP 不会被限速。

set -e

CONFIG_DIR=/usr/local/lib/ipquota
CONFIG_FILE=$CONFIG_DIR/config
NFT_FILE=$CONFIG_DIR/ipquota.nft
LOG_FILE=/var/log/ipquota.log

# 去前导零规范化：08/09 不能进 $(( )) 算术（八进制报错），010 会被按 8 算
norm_pos_int() {
  case "$1" in
    ''|*[!0-9]*) echo "$1" ;;
    *) v=$(echo "$1" | sed 's/^0*//'); echo "${v:-0}" ;;
  esac
}

# ---- 读取已保存配置（环境变量优先，其次配置文件，最后默认值）----
SAVED_QUOTA_GB=""; SAVED_LIMIT_MBPS=""; SAVED_BAN_HOURS=""
SAVED_IFACE=""; SAVED_MAIN_IP=""; SAVED_PUBLIC_IP=""
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE" 2>/dev/null || true
  SAVED_QUOTA_GB="${CFG_QUOTA_GB:-}"
  SAVED_LIMIT_MBPS="${CFG_LIMIT_MBPS:-}"
  SAVED_BAN_HOURS="${CFG_BAN_HOURS:-}"
  SAVED_IFACE="${CFG_IFACE:-}"
  SAVED_MAIN_IP="${CFG_MAIN_IP:-}"
  SAVED_PUBLIC_IP="${CFG_PUBLIC_IP:-}"
fi

QUOTA_GB="${QUOTA_GB:-${SAVED_QUOTA_GB:-10}}"
LIMIT_MBPS="${LIMIT_MBPS:-${SAVED_LIMIT_MBPS:-5}}"
BAN_HOURS="${BAN_HOURS:-${SAVED_BAN_HOURS:-1}}"
IFACE="${IFACE:-$SAVED_IFACE}"
MAIN_IP="${MAIN_IP:-$SAVED_MAIN_IP}"
PUBLIC_IP="${PUBLIC_IP:-$SAVED_PUBLIC_IP}"
# 环境变量/config 里的前导零统一规范化（08->8，010->10，000->0 判无效）
QUOTA_GB=$(norm_pos_int "$QUOTA_GB")
LIMIT_MBPS=$(norm_pos_int "$LIMIT_MBPS")
BAN_HOURS=$(norm_pos_int "$BAN_HOURS")

is_pos_int() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) [ "$1" -gt 0 ] 2>/dev/null ;;
  esac
}

validate_params() {
  QUOTA_GB=$(norm_pos_int "$QUOTA_GB")
  LIMIT_MBPS=$(norm_pos_int "$LIMIT_MBPS")
  BAN_HOURS=$(norm_pos_int "$BAN_HOURS")
  if ! is_pos_int "$QUOTA_GB" || ! is_pos_int "$LIMIT_MBPS" || ! is_pos_int "$BAN_HOURS"; then
    echo "错误：QUOTA_GB（GB）、LIMIT_MBPS（Mbps）、BAN_HOURS（小时）必须为正整数"
    exit 1
  fi
}

require_running() {
  if ! command -v nft >/dev/null 2>&1 || ! nft list table inet ipquota >/dev/null 2>&1; then
    echo "提示：ipquota 未运行或未安装，无需清理。"
    return 1
  fi
  return 0
}

is_private_ip() {
  case "$1" in
    10.*|192.168.*|127.*|169.254.*) return 0 ;;
    172.*)
      o2=$(echo "$1" | cut -d. -f2)
      case "$o2" in ''|*[!0-9]*) return 1 ;; esac
      [ "$o2" -ge 16 ] && [ "$o2" -le 31 ] ;;
    *) return 1 ;;
  esac
}

# 主IP显示：内网IP标注NAT，并带公网IP（若已查到）
ip_display() {
  if [ -z "${MAIN_IP:-}" ]; then echo "未知"; return; fi
  if is_private_ip "$MAIN_IP"; then
    if [ -n "${PUBLIC_IP:-}" ] && [ "$PUBLIC_IP" != "$MAIN_IP" ]; then
      echo "$MAIN_IP（内网IP，NAT机器）/ 公网IP $PUBLIC_IP"
    else
      echo "$MAIN_IP（内网IP，NAT机器，公网IP不同）"
    fi
  else
    echo "$MAIN_IP"
  fi
}

# ---- 自动识别网卡和本机主 IP ----
detect_net() {
  DETECTED_IFACE=""; DETECTED_IP=""
  if command -v ip >/dev/null 2>&1; then
    route_out="$(ip route get 1.1.1.1 2>/dev/null || true)"
    if [ -n "$route_out" ]; then
      DETECTED_IFACE="$(echo "$route_out" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)"
      DETECTED_IP="$(echo "$route_out" | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n 1 || true)"
    fi
    if [ -z "$DETECTED_IFACE" ]; then
      DETECTED_IFACE="$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)"
    fi
    if [ -z "$DETECTED_IP" ] && [ -n "$DETECTED_IFACE" ]; then
      DETECTED_IP="$(ip -4 addr show dev "$DETECTED_IFACE" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}' || true)"
    fi
  fi
  if [ -n "$DETECTED_IFACE" ]; then
    IFACE="$DETECTED_IFACE"
    [ -n "$DETECTED_IP" ] && MAIN_IP="$DETECTED_IP"
    # 内网IP（NAT机器）：尝试查公网IP，2秒超时，失败不阻塞
    if [ -n "${MAIN_IP:-}" ] && is_private_ip "$MAIN_IP"; then
      PUBLIC_IP=""
      if command -v curl >/dev/null 2>&1; then
        PUBLIC_IP="$(curl -4 -s --max-time 2 https://api.ipify.org 2>/dev/null || true)"
      elif command -v wget >/dev/null 2>&1; then
        PUBLIC_IP="$(wget -qO- -T 2 https://api.ipify.org 2>/dev/null || true)"
      fi
      case "$PUBLIC_IP" in *[!0-9.]*) PUBLIC_IP="" ;; esac
    else
      PUBLIC_IP="$MAIN_IP"
    fi
    echo "自动识别：网卡 $IFACE，本机主 IP $(ip_display)"
  else
    IFACE=""
    echo "提示：没检测到默认网卡，回退为不限网卡统计（多网卡机器可能误计）"
  fi
}

save_config() {
  mkdir -p "$CONFIG_DIR"
  cat > "$CONFIG_FILE" <<EOF
CFG_QUOTA_GB=$QUOTA_GB
CFG_LIMIT_MBPS=$LIMIT_MBPS
CFG_BAN_HOURS=$BAN_HOURS
CFG_IFACE=$IFACE
CFG_MAIN_IP=$MAIN_IP
CFG_PUBLIC_IP=$PUBLIC_IP
EOF
}

# ---- IP 列表与单 IP 操作（v2.5）----
# 被限速 IP：每行 "IP 剩余时间"（IPv4 在前，IPv6 在后）
list_throttled() {
  for s in throttled4 throttled6; do
    nft list set inet ipquota "$s" 2>/dev/null | awk -v RS=',' '
      /expires/ {
        ip=""; remain=""
        for (i=1; i<=NF; i++) {
          if ($i == "expires") remain=$(i+1)
          if (ip=="" && $i ~ /^[0-9a-fA-F.:]+$/ && $i ~ /[.:]/) ip=$i
        }
        if (ip != "") print ip, remain
      }' || true
  done
}

# 各 IP 用量：每行 "字节数 IP"，按用量从大到小排序
list_usage() {
  for s in usage4 usage6; do
    nft list set inet ipquota "$s" 2>/dev/null | awk -v RS=',' '
      /bytes/ {
        ip=""; bytes=0
        for (i=1; i<=NF; i++) {
          if ($i == "bytes") bytes=$(i+1)
          if (ip=="" && $i ~ /^[0-9a-fA-F.:]+$/ && $i ~ /[.:]/) ip=$i
        }
        if (ip != "" && bytes > 0) print bytes, ip
      }' || true
  done | sort -rn || true
}

fmt_bytes() {
  awk -v b="$1" 'BEGIN{
    if (b >= 1000000000) printf "%.2f GB", b/1000000000
    else if (b >= 1000000) printf "%.2f MB", b/1000000
    else printf "%.2f KB", b/1000
  }'
}

quota_pct() {
  awk -v b="$1" -v q="$QUOTA_GB" 'BEGIN{
    if (q+0 > 0) printf "%.1f%%", b/(q*1000000000)*100
    else printf "-"
  }'
}

valid_ip() {
  case "$1" in
    *:*)
      case "$1" in *[!0-9a-fA-F:.]*) return 1 ;; esac
      # 加强 IPv6 校验：拒绝 :::、多个 ::、单冒号开头/结尾、超长段、段数不对
      awk -v ip="$1" 'BEGIN{
        if (ip ~ /:::/) exit 1
        tmp = ip; dc = gsub(/::/, "#", tmp)
        if (dc > 1) exit 1
        if (ip ~ /^:[^:]/) exit 1
        if (ip ~ /[^:]:$/) exit 1
        if (ip == ":") exit 1
        n = split(ip, parts, ":"); groups = 0
        for (i = 1; i <= n; i++) {
          g = parts[i]
          if (g == "") continue
          if (g ~ /\./) {
            if (i != n) exit 1
            m = split(g, oct, ".")
            if (m != 4) exit 1
            for (j = 1; j <= 4; j++)
              if (oct[j] !~ /^[0-9]+$/ || length(oct[j]) > 3 || oct[j] + 0 > 255) exit 1
            groups += 2
          } else {
            if (g !~ /^[0-9a-fA-F]+$/ || length(g) > 4) exit 1
            groups++
          }
        }
        if (dc == 1) { if (groups > 7) exit 1 }
        else if (groups != 8) exit 1
        exit 0
      }' ;;
    *.*.*.*)
      oldifs=$IFS; IFS=.
      set -- $1
      IFS=$oldifs
      [ $# -eq 4 ] || return 1
      for o in "$@"; do
        case "$o" in ''|*[!0-9]*|????*) return 1 ;; esac
        [ "$o" -le 255 ] 2>/dev/null || return 1
      done
      return 0 ;;
    *) return 1 ;;
  esac
}

# 按 IP 家族输出 "throttledX usageX meterX"
ip_sets() {
  case "$1" in
    *:*) echo "throttled6 usage6 meter6" ;;
    *)   echo "throttled4 usage4 meter4" ;;
  esac
}

in_set() {
  nft get element inet ipquota "$1" "{ $2 }" >/dev/null 2>&1
}

# 解除单个 IP 限速；$2=keep 保留其用量计数，否则一并清零重新累计
unthrottle_one() {
  ip="$1"; mode="${2:-clear}"
  if ! valid_ip "$ip"; then
    echo "  跳过：$ip 不是有效 IP"
    return 1
  fi
  set -- $(ip_sets "$ip"); tset="$1"; uset="$2"; mset="$3"
  if ! in_set "$tset" "$ip"; then
    echo "  $ip 不在限速名单里，无需解除。"
    return 1
  fi
  nft delete element inet ipquota "$tset" "{ $ip }" 2>/dev/null || true
  nft delete element inet ipquota "$mset" "{ $ip }" 2>/dev/null || true
  if [ "$mode" = "keep" ]; then
    echo "  已解除 $ip 限速（用量计数保留）。"
  else
    nft delete element inet ipquota "$uset" "{ $ip }" 2>/dev/null || true
    echo "  已解除 $ip 限速，用量计数清零重新累计。"
  fi
}

# 清除单个 IP 用量计数（不改变限速状态）
clear_usage_one() {
  ip="$1"
  if ! valid_ip "$ip"; then
    echo "  跳过：$ip 不是有效 IP"
    return 1
  fi
  set -- $(ip_sets "$ip"); tset="$1"; uset="$2"
  if ! in_set "$uset" "$ip"; then
    echo "  $ip 没有用量记录，无需清除。"
    return 1
  fi
  nft delete element inet ipquota "$uset" "{ $ip }" 2>/dev/null || true
  if in_set "$tset" "$ip"; then
    echo "  已清除 $ip 用量计数（注意：该 IP 仍在限速中，解除限速请用菜单 6）。"
  else
    echo "  已清除 $ip 用量计数，从零重新累计。"
  fi
}

# 解析编号选择：$1=列表文件(每行首字段为IP) $2=输入 $3=输出文件(选中IP每行一个)
# 支持多选 1,3 / 1 3 / all；0、空、乱输、越界返回非0且不写输出
parse_selection() {
  total=$(awk 'END{print NR+0}' "$1")
  : > "$3"
  case "$2" in
    0|'') return 1 ;;
    all|ALL)
      awk '{print $1}' "$1" > "$3"
      [ -s "$3" ]; return ;;
  esac
  nums=$(echo "$2" | tr ',' ' ')
  for n in $nums; do
    case "$n" in
      ''|*[!0-9]*)
        echo "无效编号：$n（请输入数字编号，多选如 1,3，或 all）"
        : > "$3"; return 1 ;;
    esac
    # 去前导零；超长数字直接判越界，避免 test 整数溢出报错
    n=$(echo "$n" | sed 's/^0*//')
    [ -z "$n" ] && n=0
    if [ "${#n}" -gt 9 ] || [ "$n" -lt 1 ] || [ "$n" -gt "$total" ]; then
      echo "编号 $n 超出范围（1-$total）"
      : > "$3"; return 1
    fi
    picked=$(sed -n "${n}p" "$1" | awk '{print $1}')
    # 重复编号只处理一次
    grep -qx "$picked" "$3" 2>/dev/null || echo "$picked" >> "$3"
  done
  [ -s "$3" ]
}

show_status() {
  if [ ! -f "$CONFIG_FILE" ] && ! nft list table inet ipquota >/dev/null 2>&1; then
    echo "ipquota 未安装（无配置、无规则表）。运行 install 或菜单选 1 安装。"
    return 0
  fi
  echo "========================================"
  echo " 当前规则：满 ${QUOTA_GB}GB 限速 ${LIMIT_MBPS}Mbps（持续 ${BAN_HOURS} 小时）"
  echo " 网卡：${IFACE:-不限}    本机主 IP：$(ip_display)"
  echo "========================================"
  echo ""
  if ! command -v nft >/dev/null 2>&1 || ! nft list table inet ipquota >/dev/null 2>&1; then
    echo ">>> (ipquota 未运行)"
    return 0
  fi
  echo ">>> 被限速的 IP（限速 ${LIMIT_MBPS}Mbps）"
  tlist="$(list_throttled || true)"
  if [ -n "$tlist" ]; then
    echo "$tlist" | awk -v lim="$LIMIT_MBPS" \
      '{printf "  %d) %-40s 剩余 %-12s 限速 %sMbps\n", NR, $1, $2, lim}'
  else
    echo "  (无)"
  fi
  echo ""
  echo ">>> 各 IP 累计下载流量（按用量从大到小，额度 ${QUOTA_GB}GB；24 小时无流量计数自动清零）"
  ulist="$(list_usage || true)"
  if [ -n "$ulist" ]; then
    echo "$ulist" | {
      n=0
      while read -r bytes ip; do
        n=$((n+1))
        printf "  %d) %-40s %10s  占额度 %s\n" "$n" "$ip" "$(fmt_bytes "$bytes")" "$(quota_pct "$bytes")"
      done
    }
  else
    echo "  (无记录)"
  fi
}

flush_set() {
  nft flush set inet ipquota "$1" 2>/dev/null || true
}

# 3 一键清除限流：解除所有被限速 IP，保留累计计数（下满额度还会再限）
do_clear_throttle() {
  require_running || return 0
  flush_set throttled4; flush_set throttled6
  flush_set meter4; flush_set meter6
  echo "已清除限流：所有 IP 立即恢复满速，累计计数保留（再下满 ${QUOTA_GB}GB 还会限速）。"
}

# 4 一键清除限速：所有IP限速状态 + 累计计数全清，规则继续运行重新累计
do_clear_limit() {
  require_running || return 0
  flush_set throttled4; flush_set throttled6
  flush_set meter4; flush_set meter6
  flush_set usage4; flush_set usage6
  echo "已清除限速：所有IP限速状态和累计计数全部清零，规则继续运行，从现在重新累计。"
}

# 5 一键清除时间：只动被限速的IP——解除其限速并清其计数重新计时，
#   其他未被限IP的累计计数保留（与4全清、3只解除不清计数都不同）
do_clear_timer() {
  require_running || return 0
  for pair in "throttled4 usage4" "throttled6 usage6"; do
    set -- $pair
    nft list set inet ipquota "$1" 2>/dev/null | awk -v RS=',' '
      /expires/ {
        for (i=1; i<=NF; i++)
          if ($i ~ /^[0-9a-fA-F.:]+$/ && $i ~ /[.:]/) { print $i; break }
      }' | while read -r ip; do
      [ -n "$ip" ] && nft delete element inet ipquota "$2" "{ $ip }" 2>/dev/null || true
    done || true
  done
  flush_set throttled4; flush_set throttled6
  flush_set meter4; flush_set meter6
  echo "已清除时间：被限速IP剩余时间清零、立即满速且其计数清零重新计时，其他IP计数保留。"
}

# unthrottle [--keep] <IP> [IP...]：解除指定IP限速（默认清零其计数，--keep 保留）
do_unthrottle() {
  require_running || return 0
  mode=clear
  if [ "${1:-}" = "--keep" ]; then mode=keep; shift; fi
  if [ $# -eq 0 ]; then
    echo "用法: sh ip-quota-throttle.sh unthrottle [--keep] <IP> [IP...]"
    return 0
  fi
  for ip in "$@"; do unthrottle_one "$ip" "$mode" || true; done
}

# unthrottle-all：解除所有IP限速，保留累计计数（同菜单 3）
do_unthrottle_all() {
  require_running || return 0
  flush_set throttled4; flush_set throttled6
  flush_set meter4; flush_set meter6
  echo "已解除所有 IP 限速，累计计数保留（再下满 ${QUOTA_GB}GB 还会限速）。"
}

# clear-usage <IP> [IP...]：清除指定IP用量计数
do_clear_usage() {
  require_running || return 0
  if [ $# -eq 0 ]; then
    echo "用法: sh ip-quota-throttle.sh clear-usage <IP> [IP...]"
    return 0
  fi
  for ip in "$@"; do clear_usage_one "$ip" || true; done
}

# 菜单 6：按编号选择 IP 解除限速
menu_unthrottle() {
  require_running || return 0
  tmp="/tmp/ipquota_pick.$$"
  list_throttled > "$tmp"
  if [ ! -s "$tmp" ]; then
    echo "当前没有被限速的 IP。"
    rm -f "$tmp"; return 0
  fi
  echo "被限速 IP（限速 ${LIMIT_MBPS}Mbps）："
  awk '{printf "  %d) %-40s 剩余 %s\n", NR, $1, $2}' "$tmp"
  printf "输入编号解除（多选如 1,3；all=全部；0=取消）: "
  read -r sel || sel=0
  if ! parse_selection "$tmp" "$sel" "$tmp.sel"; then
    echo "已取消，未解除任何 IP。"
    rm -f "$tmp" "$tmp.sel"; return 0
  fi
  printf "同时清零选中 IP 的用量计数重新累计？[Y/n]: "
  read -r ans || ans=""
  case "$ans" in n|N) mode=keep ;; *) mode=clear ;; esac
  while read -r ip; do
    [ -n "$ip" ] && unthrottle_one "$ip" "$mode" || true
  done < "$tmp.sel"
  rm -f "$tmp" "$tmp.sel"
}

# 菜单 7：按编号选择 IP 清除用量计数
menu_clear_usage() {
  require_running || return 0
  tmp="/tmp/ipquota_pick.$$"
  list_usage | awk '{print $2, $1}' > "$tmp"
  if [ ! -s "$tmp" ]; then
    echo "当前没有 IP 用量记录。"
    rm -f "$tmp"; return 0
  fi
  echo "各 IP 用量（按用量从大到小，额度 ${QUOTA_GB}GB）："
  {
    n=0
    while read -r ip bytes; do
      n=$((n+1))
      printf "  %d) %-40s %10s  占额度 %s\n" "$n" "$ip" "$(fmt_bytes "$bytes")" "$(quota_pct "$bytes")"
    done
  } < "$tmp"
  printf "输入编号清除用量（多选如 1,3；all=全部；0=取消）: "
  read -r sel || sel=0
  if ! parse_selection "$tmp" "$sel" "$tmp.sel"; then
    echo "已取消，未清除任何用量。"
    rm -f "$tmp" "$tmp.sel"; return 0
  fi
  while read -r ip; do
    [ -n "$ip" ] && clear_usage_one "$ip" || true
  done < "$tmp.sel"
  rm -f "$tmp" "$tmp.sel"
}

do_uninstall() {
  if [ ! -e "$CONFIG_DIR" ] && [ ! -e /usr/local/bin/ipquota-check.sh ] && [ ! -e /etc/systemd/system/ipquota.service ] && [ ! -e /etc/local.d/ipquota.start ] && ! nft list table inet ipquota >/dev/null 2>&1; then
    echo "ipquota 未安装，无需卸载。"
    return 0
  fi
  nft delete table inet ipquota 2>/dev/null || true
  rm -rf "$CONFIG_DIR"
  rm -f /usr/local/bin/ipquota-check.sh \
        /etc/systemd/system/ipquota.service \
        /etc/local.d/ipquota.start \
        "$LOG_FILE"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now ipquota.service >/dev/null 2>&1 || true
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  if command -v crontab >/dev/null 2>&1; then
    # 只删 ipquota 行；剩下的（含注释/空行）写回，完全为空才 crontab -r
    remaining="$(crontab -l 2>/dev/null | grep -v 'ipquota-check.sh' || true)"
    if [ -z "$remaining" ]; then
      crontab -r 2>/dev/null || true
    else
      printf '%s\n' "$remaining" | crontab - 2>/dev/null || true
    fi
  fi
  echo "ipquota 已完全卸载并清理残留文件（含日志）。"
}

do_install() {
  validate_params
  if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请使用 root 权限运行安装。"
    exit 1
  fi
  detect_net

  QUOTA_BYTES=$((QUOTA_GB * 1000000000))
  LIMIT_KBYTES=$((LIMIT_MBPS * 125))
  BURST_KBYTES=$((LIMIT_KBYTES / 10))
  [ "$BURST_KBYTES" -lt 32 ] && BURST_KBYTES=32

  # 网卡匹配片段：识别到网卡就只统计该网卡出方向
  if [ -n "$IFACE" ]; then
    OIF="oifname \"$IFACE\" "
  else
    OIF=""
  fi

  if ! command -v nft >/dev/null 2>&1; then
    echo "正在安装 nftables..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update && apt-get install -y nftables
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache nftables
    fi
  fi
  command -v nft >/dev/null 2>&1 || { echo "失败：nftables 安装失败"; exit 1; }

  mkdir -p "$CONFIG_DIR"
  cat > "$NFT_FILE" <<EOF
table inet ipquota {
    set usage4 { type ipv4_addr; flags dynamic,timeout; timeout 24h; counter; size 65536; }
    set usage6 { type ipv6_addr; flags dynamic,timeout; timeout 24h; counter; size 65536; }
    set throttled4 { type ipv4_addr; flags dynamic,timeout; size 65536; }
    set throttled6 { type ipv6_addr; flags dynamic,timeout; size 65536; }
    set meter4 { type ipv4_addr; flags dynamic,timeout; timeout 1m; size 65536; }
    set meter6 { type ipv6_addr; flags dynamic,timeout; timeout 1m; size 65536; }
    chain output {
        type filter hook output priority 0; policy accept;
        ${OIF}ct direction reply meta l4proto tcp tcp flags & rst == rst return
        ${OIF}ct state established,related ct direction reply ip daddr @throttled4 update @meter4 { ip daddr limit rate over $LIMIT_KBYTES kbytes/second burst $BURST_KBYTES kbytes } drop
        ${OIF}ct state established,related ct direction reply ip6 daddr @throttled6 update @meter6 { ip6 daddr limit rate over $LIMIT_KBYTES kbytes/second burst $BURST_KBYTES kbytes } drop
        ${OIF}ct state established,related ct direction reply ip daddr @throttled4 return
        ${OIF}ct state established,related ct direction reply ip6 daddr @throttled6 return
        ${OIF}ct state established,related ct direction reply update @usage4 { ip daddr }
        ${OIF}ct state established,related ct direction reply update @usage6 { ip6 daddr }
    }
}
EOF

  nft delete table inet ipquota 2>/dev/null || true
  if ! nft -f "$NFT_FILE"; then
    echo "失败：无法加载 nftables 规则（若为 LXC/OpenVZ 小鸡，可能缺少 CAP_NET_ADMIN 权限）。"
    exit 1
  fi
  nft list table inet ipquota >/dev/null 2>&1 || { echo "失败：规则表不存在，未生效"; exit 1; }

  cat > /usr/local/bin/ipquota-check.sh <<EOF
#!/bin/sh
QUOTA_BYTES=$QUOTA_BYTES
BAN_HOURS=$BAN_HOURS
LIMIT_MBPS=$LIMIT_MBPS
LOG_FILE=$LOG_FILE
# 自愈：规则表被其他防火墙 reload 冲掉时自动 reload，失败写日志不崩
if ! nft list table inet ipquota >/dev/null 2>&1; then
  if nft -f /usr/local/lib/ipquota/ipquota.nft 2>/dev/null; then
    echo "\$(date '+%F %T') self-heal: ipquota table missing, reloaded" >> "\$LOG_FILE"
  else
    echo "\$(date '+%F %T') self-heal FAILED: cannot reload ipquota table" >> "\$LOG_FILE"
    exit 0
  fi
fi
check_set() {
  usage_set="\$1"; throttled_set="\$2"
  nft list set inet ipquota "\$usage_set" 2>/dev/null | awk -v RS=',' '
    /bytes/ {
      ip=""; bytes=0
      for (i=1; i<=NF; i++) {
        if (\$i == "bytes") bytes=\$(i+1)
        if (ip=="" && \$i ~ /^[0-9a-fA-F.:]+\$/ && \$i ~ /[.:]/) ip=\$i
      }
      if (ip != "" && bytes > 0) print ip, bytes
    }' | while read -r ip bytes; do
    if [ "\$bytes" -ge "\$QUOTA_BYTES" ]; then
      nft add element inet ipquota "\$throttled_set" "{ \$ip timeout \${BAN_HOURS}h }" 2>/dev/null
      nft delete element inet ipquota "\$usage_set" "{ \$ip }" 2>/dev/null
      echo "\$(date '+%F %T') throttle \$ip downloaded=\$bytes bytes, limit \${LIMIT_MBPS}Mbps for \${BAN_HOURS}h" >> "\$LOG_FILE"
    fi
  done
}
check_set usage4 throttled4
check_set usage6 throttled6
EOF
  chmod +x /usr/local/bin/ipquota-check.sh

  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    NFT_BIN="$(command -v nft)"
    cat > /etc/systemd/system/ipquota.service <<EOF
[Unit]
Description=Per-IP download quota throttle (nftables)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'nft delete table inet ipquota 2>/dev/null; nft -f /usr/local/lib/ipquota/ipquota.nft'
ExecStop=$NFT_BIN delete table inet ipquota
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload || true
    systemctl enable --now ipquota.service >/dev/null 2>&1 || systemctl start ipquota.service >/dev/null 2>&1 || true
  elif command -v rc-update >/dev/null 2>&1; then
    cat > /etc/local.d/ipquota.start <<'EOF'
#!/bin/sh
nft delete table inet ipquota 2>/dev/null
nft -f /usr/local/lib/ipquota/ipquota.nft
EOF
    chmod +x /etc/local.d/ipquota.start
    rc-update add local default >/dev/null 2>&1 || true
  fi

  if command -v crontab >/dev/null 2>&1; then
    ( (crontab -l 2>/dev/null | grep -v 'ipquota-check.sh' || true); echo "* * * * * /usr/local/bin/ipquota-check.sh" ) | crontab -
  fi
  if command -v rc-service >/dev/null 2>&1; then
    rc-service crond status >/dev/null 2>&1 || rc-service dcron status >/dev/null 2>&1 || rc-service crond start >/dev/null 2>&1 || true
  fi

  save_config
  echo "========================================"
  echo " ipquota 安装成功！"
  echo " 网卡：${IFACE:-不限} / 主 IP：$(ip_display)"
  echo " 规则：单 IP 下满 ${QUOTA_GB}GB -> 限速 ${LIMIT_MBPS}Mbps -> ${BAN_HOURS} 小时后自动解除（IPv4+IPv6）"
  echo " 日志：$LOG_FILE"
  echo "========================================"
}

# ---- 交互输入：回车用当前值，非法重问 ----
ask_pos_int() {
  # $1 提示  $2 当前值  结果放 ASK_RESULT
  while true; do
    printf "%s [当前 %s，回车不改]: " "$1" "$2"
    read -r ans || ans=""
    if [ -z "$ans" ]; then
      ASK_RESULT="$2"; return 0
    fi
    if is_pos_int "$ans"; then
      ASK_RESULT=$(norm_pos_int "$ans"); return 0
    fi
    echo "输入无效，请输入正整数，或直接回车用当前值。"
  done
}

menu_install() {
  echo "依次设置三个数（回车用当前/默认值）："
  ask_pos_int "流量额度（单位 GB）" "$QUOTA_GB";   QUOTA_GB="$ASK_RESULT"
  ask_pos_int "限速速度（单位 Mbps）" "$LIMIT_MBPS"; LIMIT_MBPS="$ASK_RESULT"
  ask_pos_int "解除时间（单位 小时）" "$BAN_HOURS";  BAN_HOURS="$ASK_RESULT"
  do_install
}

show_menu() {
  while true; do
    echo ""
    echo "========== 单 IP 下载额度限速 v2.5 =========="
    echo " 当前：满 ${QUOTA_GB}GB 限速 ${LIMIT_MBPS}Mbps，${BAN_HOURS} 小时后解除（24h无流量计数清零）"
    echo " 网卡：${IFACE:-未识别}    本机主 IP：$(ip_display)"
    echo "--------------------------------------------"
    echo " 1) 安装/更新规则（自己设置额度GB/限速Mbps/时间小时）"
    echo " 2) 查看状态（谁被限速、各 IP 累计流量）"
    echo " 3) 一键清除限流（解除所有被限速IP，保留累计计数）"
    echo " 4) 一键清除限速（所有IP限速+计数全清，重新累计）"
    echo " 5) 一键清除时间（只解除被限IP并清其计数，其他IP计数保留）"
    echo " 6) 选择 IP 解除限速（按编号，可多选）"
    echo " 7) 选择 IP 清除用量计数（按编号，可多选）"
    echo " 8) 完全卸载"
    echo " 0) 退出"
    echo "============================================"
    printf "请选择 [0-8]: "
    read -r choice || choice=0
    case "$choice" in
      1) menu_install ;;
      2) show_status ;;
      3) do_clear_throttle ;;
      4) do_clear_limit ;;
      5) do_clear_timer ;;
      6) menu_unthrottle ;;
      7) menu_clear_usage ;;
      8) do_uninstall ;;
      0) echo "退出。"; exit 0 ;;
      *) echo "无效选项，请输入 0-8。" ;;
    esac
  done
}

cmd="${1:-menu}"
[ $# -gt 0 ] && shift
case "$cmd" in
  menu)           show_menu ;;
  install)        do_install ;;
  status)         show_status ;;
  clear-throttle) do_clear_throttle ;;
  clear-limit)    do_clear_limit ;;
  clear-timer)    do_clear_timer ;;
  unthrottle)     do_unthrottle "$@" ;;
  unthrottle-all) do_unthrottle_all ;;
  clear-usage)    do_clear_usage "$@" ;;
  uninstall)      do_uninstall ;;
  *)
    echo "用法: sh ip-quota-throttle.sh [menu|install|status|clear-throttle|clear-limit|clear-timer|unthrottle <IP>|unthrottle-all|clear-usage <IP>|uninstall]"
    echo "参数: QUOTA_GB=额度GB LIMIT_MBPS=限速Mbps BAN_HOURS=解除小时 sh ip-quota-throttle.sh install"
    exit 1
    ;;
esac
