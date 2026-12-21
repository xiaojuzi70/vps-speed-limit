#!/bin/sh
# 单 IP 下载额度限速 v2.3（Debian + Alpine 通用，纯 nftables，不碰 tc）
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
#   sh ip-quota-throttle.sh uninstall       # 完全卸载
#
# 注意：只适用于直连节点（Reality / SS 直连等）。CF 隧道节点不能用。

set -e

CONFIG_DIR=/usr/local/lib/ipquota
CONFIG_FILE=$CONFIG_DIR/config
NFT_FILE=$CONFIG_DIR/ipquota.nft
LOG_FILE=/var/log/ipquota.log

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

is_pos_int() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) [ "$1" -gt 0 ] 2>/dev/null ;;
  esac
}

validate_params() {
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
  echo ">>> 被限速的 IP（IPv4 / IPv6）"
  if ! command -v nft >/dev/null 2>&1 || ! nft list table inet ipquota >/dev/null 2>&1; then
    echo "  (ipquota 未运行)"
    return 0
  fi
  print_throttled() {
    nft list set inet ipquota "$1" 2>/dev/null | awk -v RS=',' '
      /expires/ {
        ip=""; remain=""
        for (i=1; i<=NF; i++) {
          if ($i == "expires") remain=$(i+1)
          if (ip=="" && $i ~ /^[0-9a-fA-F.:]+$/ && $i ~ /[.:]/) ip=$i
        }
        if (ip != "") printf "  %-40s 剩余 %s\n", ip, remain
      }' || true
  }
  t4="$(print_throttled throttled4 || true)"
  t6="$(print_throttled throttled6 || true)"
  if [ -n "$t4" ]; then echo "$t4"; fi
  if [ -n "$t6" ]; then echo "$t6"; fi
  if [ -z "$t4" ] && [ -z "$t6" ]; then echo "  (无)"; fi
  echo ""
  echo ">>> 各 IP 累计下载流量"
  print_usage() {
    nft list set inet ipquota "$1" 2>/dev/null | awk -v RS=',' '
      /bytes/ {
        ip=""; bytes=0
        for (i=1; i<=NF; i++) {
          if ($i == "bytes") bytes=$(i+1)
          if (ip=="" && $i ~ /^[0-9a-fA-F.:]+$/ && $i ~ /[.:]/) ip=$i
        }
        if (ip != "" && bytes > 0) {
          if (bytes >= 1000000000) printf "  %-40s %.2f GB\n", ip, bytes/1000000000
          else if (bytes >= 1000000) printf "  %-40s %.2f MB\n", ip, bytes/1000000
          else printf "  %-40s %.2f KB\n", ip, bytes/1000
        }
      }' || true
  }
  u4="$(print_usage usage4 || true)"
  u6="$(print_usage usage6 || true)"
  if [ -n "$u4" ]; then echo "$u4"; fi
  if [ -n "$u6" ]; then echo "$u6"; fi
  if [ -z "$u4" ] && [ -z "$u6" ]; then echo "  (无记录)"; fi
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
    remaining="$(crontab -l 2>/dev/null | grep -v 'ipquota-check.sh' | grep -v '^#' | grep -v '^$' || true)"
    if [ -z "$remaining" ]; then
      crontab -r 2>/dev/null || true
    else
      (crontab -l 2>/dev/null | grep -v 'ipquota-check.sh' || true) | crontab - 2>/dev/null || true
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
    cat > /etc/systemd/system/ipquota.service <<'EOF'
[Unit]
Description=Per-IP download quota throttle (nftables)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'nft delete table inet ipquota 2>/dev/null; nft -f /usr/local/lib/ipquota/ipquota.nft'
ExecStop=/usr/sbin/nft delete table inet ipquota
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
      ASK_RESULT="$ans"; return 0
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
    echo "========== 单 IP 下载额度限速 v2.3 =========="
    echo " 当前：满 ${QUOTA_GB}GB 限速 ${LIMIT_MBPS}Mbps，${BAN_HOURS} 小时后解除"
    echo " 网卡：${IFACE:-未识别}    本机主 IP：$(ip_display)"
    echo "--------------------------------------------"
    echo " 1) 安装/更新规则（自己设置额度GB/限速Mbps/时间小时）"
    echo " 2) 查看状态（谁被限速、各 IP 累计流量）"
    echo " 3) 一键清除限流（解除所有被限速IP，保留累计计数）"
    echo " 4) 一键清除限速（所有IP限速+计数全清，重新累计）"
    echo " 5) 一键清除时间（只解除被限IP并清其计数，其他IP计数保留）"
    echo " 6) 完全卸载"
    echo " 0) 退出"
    echo "============================================"
    printf "请选择 [0-6]: "
    read -r choice || choice=0
    case "$choice" in
      1) menu_install ;;
      2) show_status ;;
      3) do_clear_throttle ;;
      4) do_clear_limit ;;
      5) do_clear_timer ;;
      6) do_uninstall ;;
      0) echo "退出。"; exit 0 ;;
      *) echo "无效选项，请输入 0-6。" ;;
    esac
  done
}

case "${1:-menu}" in
  menu)           show_menu ;;
  install)        do_install ;;
  status)         show_status ;;
  clear-throttle) do_clear_throttle ;;
  clear-limit)    do_clear_limit ;;
  clear-timer)    do_clear_timer ;;
  uninstall)      do_uninstall ;;
  *)
    echo "用法: sh ip-quota-throttle.sh [menu|install|status|clear-throttle|clear-limit|clear-timer|uninstall]"
    echo "参数: QUOTA_GB=额度GB LIMIT_MBPS=限速Mbps BAN_HOURS=解除小时 sh ip-quota-throttle.sh install"
    exit 1
    ;;
esac
